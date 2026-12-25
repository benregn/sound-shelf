defmodule SoundShelf.Media.FFmpeg do
  @moduledoc """
  Internal FFmpeg invocation and media-format policy for the media namespace.

  This shared substrate resolves owned sources, validates the supported codec
  and container pairs, builds shell-free measurement, encoding, verification
  and stream-hashing argument arrays, isolates MOV inputs, and parses FFmpeg
  progress, diagnostics and loudness statistics. It is not part of the public
  media facade.
  """

  alias SoundShelf.Audio
  alias SoundShelf.Storage

  @target_loudness -16.0
  @target_lra 7.0
  @target_true_peak -2.0
  @max_loudness_calibration_passes 3
  @calibrated_loudness_tolerance 0.5
  # Native AAC can overshoot the post-loudnorm PCM true peak. This target is
  # measured against the high-crest fixture and the authorized recording.
  @aac_target_true_peak -4.125
  # The sample rates libmp3lame accepts for MPEG audio.
  @mp3_sample_rates [8_000, 11_025, 12_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000]
  # The sample rates FFmpeg's native AAC encoder accepts.
  @aac_sample_rates [
    7_350,
    8_000,
    11_025,
    12_000,
    16_000,
    22_050,
    24_000,
    32_000,
    44_100,
    48_000,
    64_000,
    88_200,
    96_000
  ]
  # FFmpeg writes a progress block at most this often. One block per hour
  # keeps the diagnostic output of a long recording bounded.
  @progress_period_seconds 3600
  # An invocation the caller taps reports more often, so a person watching
  # the import sees the position move. The reports are exempt from the
  # diagnostic budget, so their count never threatens the capture.
  @live_progress_period_seconds 5
  @default_timeout 6 * 60 * 60 * 1_000
  @default_output_limit 262_144
  @default_diagnostic_limit 262_144

  def target_loudness, do: @target_loudness

  def resolve(reference, opts) do
    case Storage.resolve_source(reference, storage_options(opts)) do
      {:ok, source} -> {:ok, source}
      {:error, _reason} -> {:error, :invalid_reference}
    end
  end

  def supported_format(media) do
    with {:ok, stream} <- audio_stream(media),
         :ok <- check_pair(media.codec, media.container),
         :ok <- check_channels(stream.channels),
         :ok <- check_sample_rate(media.codec, stream.sample_rate) do
      {:ok,
       %{
         codec: media.codec,
         demuxer: media.container,
         sample_rate: stream.sample_rate,
         channels: stream.channels
       }}
    end
  end

  defp audio_stream(media) do
    case Enum.find(media.streams, &(&1.type == "audio")) do
      nil -> {:error, :invalid_media}
      stream -> {:ok, stream}
    end
  end

  defp check_pair("mp3", "mp3"), do: :ok
  defp check_pair("aac", "mov"), do: :ok
  defp check_pair(_codec, _container), do: {:error, :unsupported_format}

  defp check_channels(channels) when channels in [1, 2], do: :ok
  defp check_channels(_channels), do: {:error, :unsupported_channels}

  defp check_sample_rate("mp3", rate) when rate in @mp3_sample_rates, do: :ok
  defp check_sample_rate("aac", rate) when rate in @aac_sample_rates, do: :ok
  defp check_sample_rate(_codec, _rate), do: {:error, :unsupported_sample_rate}

  # The probe rejects a candidate that does not keep the source's approved
  # codec/container pair. This states the requirement for the verification
  # result explicitly.
  def check_candidate_codec(media, context) do
    audio = Enum.find(media.streams, &(&1.type == "audio"))
    codec = context.codec

    if media.container == context.demuxer and match?(%{codec: ^codec}, audio) do
      :ok
    else
      {:error, :invalid_candidate_media}
    end
  end

  # The candidate must also keep the source's encoded sample rate and channel
  # count instead of silently resampling or remixing.
  def check_candidate_layout(media, context) do
    audio = Enum.find(media.streams, &(&1.type == "audio"))
    sample_rate = context.sample_rate
    channels = context.channels

    if match?(%{sample_rate: ^sample_rate, channels: ^channels}, audio) do
      :ok
    else
      {:error, :invalid_candidate_media}
    end
  end

  # The compressed audio stream is hashed without decoding, so identical
  # hashes prove a stream copy kept the audio bytes exactly.
  def audio_stream_hash(path, demuxer, opts) do
    arguments =
      ["-hide_banner", "-nostdin", "-v", "error"] ++
        input_arguments(demuxer, path) ++
        ["-map", "0:a:0", "-c", "copy", "-f", "streamhash", "-hash", "sha256", "-"]

    with {:ok, executable} <- executable(opts),
         {:ok, output} <- Audio.run(executable, arguments, runner_options(opts)) do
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

  # The measurement pass measures the source loudness and reports how much
  # audio the source really decodes to.
  def measure(source, format, opts) do
    with {:ok, executable} <- executable(opts),
         {:ok, output} <-
           Audio.run(
             executable,
             measurement_arguments(source, format, opts),
             tracked_runner_options(opts, measurement_pass(opts))
           ),
         {:ok, stats} <- parse_stats(output.stdout),
         {:ok, values} <- measured_values(stats),
         {:ok, duration} <- decoded_duration(output.stderr) do
      {:ok, %{values: values, duration: duration}}
    end
  end

  # The measurement purpose of this call. The preparation measures the
  # source; the published-master verification measures it again for its
  # own baseline. Media-internal and trusted, never a job argument.
  defp measurement_pass(opts) do
    Keyword.get(opts, :measurement_pass, :measure_source)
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

  # Float.parse rejects malformed and non-finite values, so a measurement that
  # is not a finite number never reaches the encoder or the result.
  def measured_number(stats, key) do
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

  def probe_candidate(path, opts) do
    case Audio.probe(path, probe_options(opts)) do
      {:ok, media} -> {:ok, media}
      {:error, :timeout} -> {:error, :timeout}
      {:error, :output_limit} -> {:error, :output_limit}
      {:error, _reason} -> {:error, :invalid_candidate_media}
    end
  end

  # The measurement and the verification map the source's one audio stream
  # explicitly. An automatic stream selection would also select an attached
  # picture, and the reported output timestamp would then describe the
  # picture instead of the decoded audio.
  defp measurement_arguments(source, format, opts) do
    period = opts |> progress_period() |> Integer.to_string()

    [
      "-hide_banner",
      "-nostdin",
      "-v",
      "error",
      "-stats_period",
      period,
      "-progress",
      "pipe:2"
    ] ++
      input_arguments(format.demuxer, source) ++
      [
        "-map",
        "0:a:0",
        "-af",
        loudnorm_filter("print_format=json:stats_file=-", target_true_peak(format)),
        "-f",
        "null",
        "-"
      ]
  end

  def verification_arguments(path, demuxer, opts \\ []) do
    period = opts |> progress_period() |> Integer.to_string()

    [
      "-hide_banner",
      "-nostdin",
      "-v",
      "error",
      "-xerror",
      "-stats_period",
      period,
      "-progress",
      "pipe:2"
    ] ++
      input_arguments(demuxer, path) ++
      [
        "-map",
        "0:a:0",
        "-af",
        loudnorm_filter("print_format=json:stats_file=-"),
        "-f",
        "null",
        "-"
      ]
  end

  # Dynamic loudnorm does not guarantee its integrated output when the true
  # peak constraint forces limiting. Measure the exact encode filter to null
  # and adjust its offset a bounded number of times before the one lossy
  # encode. Linear normalization already applies the required gain exactly,
  # so it needs no calibration.
  def calibrate_measurement(source, format, measurement, opts) do
    if linear_normalization?(format, measurement) do
      {:ok, measurement}
    else
      calibrate_dynamic_measurement(source, format, measurement, opts)
    end
  end

  defp linear_normalization?(format, measurement) do
    gain = @target_loudness - measurement.input_i

    measurement.input_tp + gain <= target_true_peak(format) and
      measurement.input_lra <= @target_lra
  end

  defp calibrate_dynamic_measurement(source, format, measurement, opts) do
    calibration_passes(source, format, measurement, opts, @max_loudness_calibration_passes, nil)
  end

  defp calibration_passes(source, format, measurement, opts, passes_left, best) do
    pass = {:calibrate, @max_loudness_calibration_passes - passes_left + 1}

    with {:ok, executable} <- executable(opts),
         {:ok, output} <-
           Audio.run(
             executable,
             calibration_arguments(source, format, measurement, opts),
             tracked_runner_options(opts, pass)
           ),
         {:ok, stats} <- parse_stats(output.stdout),
         {:ok, output_i} <- measured_number(stats, "output_i"),
         {:ok, residual} <- measured_number(stats, "target_offset") do
      error = abs(output_i - @target_loudness)
      best = closer_calibration(best, measurement, error)

      cond do
        normalization_type(stats) == :linear or error <= @calibrated_loudness_tolerance ->
          {:ok, measurement}

        passes_left == 1 ->
          {best_measurement, _error} = best
          {:ok, best_measurement}

        true ->
          adjusted_offset =
            (measurement.target_offset + residual)
            |> max(-99.0)
            |> min(99.0)

          adjusted = %{measurement | target_offset: adjusted_offset}
          calibration_passes(source, format, adjusted, opts, passes_left - 1, best)
      end
    end
  end

  defp closer_calibration(nil, measurement, error), do: {measurement, error}

  defp closer_calibration({_best_measurement, best_error} = best, measurement, error) do
    if error < best_error, do: {measurement, error}, else: best
  end

  # The calibration output is null, but the input isolation, audio mapping,
  # loudnorm filter and output layout are exactly those of the encode. Only
  # metadata, artwork, the lossy encoder and the candidate path are absent.
  defp calibration_arguments(source, format, measurement, opts) do
    [
      "-hide_banner",
      "-nostdin",
      "-v",
      "error"
    ] ++
      progress_arguments(opts) ++
      input_arguments(format.demuxer, source) ++
      [
        "-map",
        "0:a:0",
        "-af",
        loudnorm_filter(encode_filter_options(measurement), target_true_peak(format)),
        "-ar",
        Integer.to_string(format.sample_rate),
        "-ac",
        Integer.to_string(format.channels),
        "-f",
        "null",
        "-"
      ]
  end

  def encode_arguments(source, format, measurement, path, expected_tags, artwork, opts \\ []) do
    [
      "-hide_banner",
      "-nostdin",
      "-v",
      "error",
      "-n"
    ] ++
      progress_arguments(opts) ++
      input_arguments(format.demuxer, source) ++
      [
        "-map",
        "0:a:0",
        "-map_metadata",
        "0",
        "-map_chapters",
        "0",
        "-af",
        loudnorm_filter(encode_filter_options(measurement), target_true_peak(format)),
        "-ar",
        Integer.to_string(format.sample_rate),
        "-ac",
        Integer.to_string(format.channels)
      ] ++
      artwork_arguments(artwork) ++
      encoder_arguments(format) ++
      metadata_arguments(expected_tags) ++
      [
        "-f",
        output_muxer(format.codec),
        path
      ]
  end

  # The supported attached picture is copied into the candidate inside the
  # same encode, so the audio is never encoded twice. An unsupported picture
  # is not mapped at all.
  defp artwork_arguments(%{status: :supported}) do
    ["-map", "0:v:0", "-c:v", "copy", "-disposition:v:0", "attached_pic"]
  end

  defp artwork_arguments(_artwork), do: []

  # The candidate carries the entered title and author, the supplied optional
  # values and the preserved source tags. Every one of them is written
  # explicitly, so the result does not depend on the muxer copying them.
  defp metadata_arguments(expected_tags) do
    Enum.flat_map(expected_tags, fn {tag, value} ->
      ["-metadata", "#{tag}=#{value}"]
    end)
  end

  # Every input pass permits only local files and forces the source's one
  # approved demuxer. A MOV input additionally has its external data
  # references and absolute-path aliases disabled, all before -i.
  def input_arguments(demuxer, path) do
    ["-protocol_whitelist", "file", "-f", demuxer] ++
      mov_isolation(demuxer) ++ ["-i", path]
  end

  defp mov_isolation("mov"), do: ["-enable_drefs", "0", "-use_absolute_path", "0"]
  defp mov_isolation(_demuxer), do: []

  def encoder_arguments(%{codec: "mp3"}), do: ["-c:a", "libmp3lame", "-q:a", "2"]

  def encoder_arguments(%{codec: "aac", channels: 1}),
    do: ["-c:a", "aac", "-profile:a", "aac_low", "-b:a", "64k"]

  def encoder_arguments(%{codec: "aac", channels: 2}),
    do: ["-c:a", "aac", "-profile:a", "aac_low", "-b:a", "128k"]

  def output_muxer("mp3"), do: "mp3"
  def output_muxer("aac"), do: "ipod"

  # A clean run writes only progress blocks to the diagnostic stream. Any
  # other line is an FFmpeg error, so the decode did not complete.
  def clean_diagnostics?(stderr) do
    stderr
    |> String.split("\n", trim: true)
    |> Enum.all?(&progress_line?/1)
  end

  defp progress_line?(line) do
    Regex.match?(~r/^[a-z_]+=/, line)
  end

  # The decoded duration is the last output timestamp FFmpeg reported. It
  # describes the audio that was really decoded, not the duration the
  # container advertises.
  def decoded_duration(stderr) do
    case progress_value(stderr, "out_time_us") do
      {:ok, microseconds} when microseconds > 0 ->
        {:ok, microseconds / 1_000_000}

      _other ->
        {:error, :decode_failed}
    end
  end

  defp progress_value(stderr, key) do
    value =
      stderr
      |> String.split("\n")
      |> Enum.reverse()
      |> Enum.find_value(fn line ->
        case String.split(line, "=", parts: 2) do
          [^key, value] -> value
          _other -> nil
        end
      end)

    case value do
      nil ->
        :error

      value ->
        case Integer.parse(value) do
          {number, ""} -> {:ok, number}
          _other -> :error
        end
    end
  end

  defp loudnorm_filter(options, true_peak \\ @target_true_peak) do
    "loudnorm=I=#{@target_loudness}:TP=#{true_peak}:#{options}"
  end

  defp target_true_peak(%{codec: "aac"}), do: @aac_target_true_peak
  defp target_true_peak(_format), do: @target_true_peak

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

  def parse_stats(stdout) do
    case Jason.decode(stdout) do
      {:ok, stats} when is_map(stats) -> {:ok, stats}
      _other -> {:error, :invalid_measurement}
    end
  end

  # The encode statistics only report which normalization mode was applied, so
  # an unreadable report never fails an otherwise successful encode.
  def encode_stats(stdout) do
    case parse_stats(stdout) do
      {:ok, stats} -> stats
      {:error, _reason} -> %{}
    end
  end

  def normalization_type(stats) do
    case stats do
      %{"normalization_type" => "linear"} -> :linear
      %{"normalization_type" => "dynamic"} -> :dynamic
      _other -> nil
    end
  end

  def executable(opts) do
    case Keyword.get(opts, :executable, System.find_executable("ffmpeg")) do
      executable when is_binary(executable) -> {:ok, executable}
      _other -> {:error, :executable_not_found}
    end
  end

  # The progress flags of one tracked invocation. Measurement and strict
  # verification always report on the diagnostic pipe with the one-hour
  # period, so for them only the period changes. Calibration and encoding
  # report only when the caller taps this invocation; without the tap
  # their argument array is exactly the one it always was.
  def progress_arguments(opts) do
    if progress_opted_in?(opts) do
      [
        "-stats_period",
        Integer.to_string(@live_progress_period_seconds),
        "-progress",
        "pipe:2"
      ]
    else
      []
    end
  end

  # The runner options of one tracked invocation, binding the exact pass
  # into the tap. Only the `(runner_pid, event)` pair crosses the capture
  # boundary. Without the trusted per-call callback the options — and
  # therefore the capture path — are exactly the untapped ones.
  def tracked_runner_options(opts, pass) do
    case Keyword.get(opts, :on_progress) do
      callback when is_function(callback, 3) ->
        opts
        |> runner_options()
        |> Keyword.put(:on_ffmpeg_progress, &callback.(pass, &1, &2))

      _not_opted_in ->
        runner_options(opts)
    end
  end

  # The reporting period of the always-reporting measurement and
  # verification passes: live when tapped, one hour otherwise.
  defp progress_period(opts) do
    if progress_opted_in?(opts) do
      @live_progress_period_seconds
    else
      @progress_period_seconds
    end
  end

  defp progress_opted_in?(opts), do: is_function(Keyword.get(opts, :on_progress), 3)

  def runner_options(opts) do
    [
      timeout: Keyword.get(opts, :timeout, @default_timeout),
      output_limit: Keyword.get(opts, :output_limit, @default_output_limit),
      diagnostic_limit: Keyword.get(opts, :diagnostic_limit, @default_diagnostic_limit)
    ]
  end

  def probe_options(opts), do: Keyword.get(opts, :probe, [])

  def storage_options(opts) do
    Keyword.take(opts, [:root, :sync_directory_fun, :before_claim_link])
  end
end
