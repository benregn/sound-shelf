defmodule SoundShelf.HLS do
  @moduledoc """
  Standalone producer for one completed HLS recording.

  The producer fetches exactly one bounded media playlist, acquires its
  segments in order, decrypts them when the snapshot declares one identity
  AES-128 key, and remuxes the acquired MPEG-TS recording locally into an
  owned MP3 or AAC/M4A source.

  It is DB-free. It creates no resource, no job and no endpoint, it publishes
  nothing and it never marks anything ready. Its only durable effect is one
  owned source file beneath an existing reservation, reached through the
  existing storage path: `allocate_source_attempt/2` -> one fixed complete
  source -> `finish_source_attempt/3`.

  ## Supported subset

  Only the shape of the observed recording is supported: a version 3 media
  playlist with an end list, finite positive segment durations, and at most
  one identity AES-128 key with an explicit IV. Every other acquisition
  affecting feature is refused by `SoundShelf.HLS.Manifest` instead of being
  ignored.

  The acquired media has to be MPEG-TS carrying exactly one MP3 or AAC audio
  stream. Every segment is probed and decoded on its own before it is
  assembled, so an empty, foreign or corrupt segment fails clearly instead
  of disappearing into the assembled recording. The container and the codec
  are facts about the bytes, never a guess from a file name.

  ## Budgets and limits

  One shared transport budget covers the manifest, the key, every segment and
  every redirect hop. One overall deadline covers the local work as well: the
  parse, the decryption, the file work, the probes, the remux and the
  finishing of the source. The remaining time is passed to every local
  invocation, and an expired deadline is refused before a success is
  reported.

  The assembled recording and the finished source are both bounded by a
  finite source limit. The remux writes through a file size cap of its own,
  because a truncated source is refused by the decode and the duration check
  instead of being published.

  The local FFmpeg and FFprobe invocations use argument arrays, a null stdin,
  the forced local demuxer and the local `file` protocol only. No remote
  manifest, key or segment reference ever reaches them.

  ## Results and diagnostics

  The successful result is the existing neutral source reference of
  `SoundShelf.Storage`: the generated identity, the storage directory and the
  relative source path. It carries no absolute path.

  The error reasons are plain atoms, or a status tuple for an ordinary HTTP
  error status. They never contain a URL, a host, a key, a token, a path or a
  raw diagnostic, so they are safe to record.

  ## Metadata, chapters and artwork

  The producer copies the metadata and the chapters the acquired recording
  carries and it infers none. That is a copy of what the recording carries,
  not a guarantee about every recording: the supported MPEG-TS shape of the
  observed recording carries no chapters, no artwork and no usable tags, so
  a supported recording transfers none of them.

  Artwork is not part of the supported payload shape. A recording with a
  second stream is refused as an unsupported payload shape instead of being
  silently reduced to its first audio stream, so no stream is ever dropped
  unnoticed. The entered title and author are applied by the separate
  preparation step, `SoundShelf.Media.prepare_source/3`.
  """

  alias SoundShelf.HLS.HTTP
  alias SoundShelf.HLS.HTTP.Destination
  alias SoundShelf.HLS.Manifest
  alias SoundShelf.Media.Runner
  alias SoundShelf.Storage

  require Logger

  # The finite settings of the acquisition plan.
  @max_manifest_bytes 1_048_576
  @max_segment_bytes 33_554_432
  @key_bytes 16
  @aes_block_bytes 16
  @default_timeout 6 * 60 * 60 * 1_000
  @default_output_limit 1_048_576
  @default_diagnostic_limit 262_144
  @default_max_requests 20_000
  @default_max_bytes 1_073_741_824
  @default_max_source_bytes 1_073_741_824
  @default_overall_timeout_ms 14_400_000
  @default_idle_timeout_ms 15_000
  @default_request_timeout_ms 60_000
  @default_max_redirects 3

  # The acquired recording has to be plausible against the declared duration
  # of the snapshot. MPEG-TS timing and AAC framing move the decoded duration
  # by a fraction of a second, so the bound is one second or one percent.
  @duration_absolute_tolerance 1.0
  @duration_relative_tolerance 0.01

  # The two owned scratch files of the attempt: the segment that is checked
  # and the recording that is assembled from the checked segments.
  @segment_scratch_name "segment.ts"
  @assembled_scratch_name "input.ts"

  # FFmpeg writes a progress block at most this often, which keeps the
  # diagnostic output of a long recording bounded.
  @progress_period_seconds 3600

  @typedoc "A safe acquisition failure reason."
  @type reason :: atom() | {:http_status, non_neg_integer()}

  @doc """
  Acquires one completed HLS recording into an owned local source.

  `reservation` is a trusted reservation reference from
  `SoundShelf.Storage.reserve_audiobook/2` and `url` is the playlist URL.
  The caller supplies the URL only: no path, no file name, no codec choice
  and no technical override.

  The remaining options are trusted application settings: the storage `root`,
  the shared `budget` settings of the transport, the finite `limits` of the
  acquisition, the transport controls of a request, the transport settings of
  a controlled test destination and the `storage_opts` of the storage path.

  The result is the existing neutral source reference. A failure removes the
  owned scratch and the failed source, keeps the reservation and every
  sibling attempt, and returns the primary reason even when the cleanup
  itself is refused.
  """
  @spec acquire(map(), String.t(), keyword()) :: {:ok, map()} | {:error, reason()}
  def acquire(reservation, url, opts \\ []) do
    with {:ok, settings} <- settings(opts) do
      run(reservation, url, settings)
    end
  end

  defp run(reservation, url, settings) do
    budget = HTTP.new_budget(settings.budget)

    with {:ok, plan, budget} <- fetch_manifest(url, budget, settings),
         {:ok, key, budget} <- fetch_key(plan, budget, settings),
         {:ok, attempt} <- allocate_attempt(reservation, settings) do
      acquire_media(plan, key, attempt, budget, settings)
    end
  end

  # The manifest is fetched and parsed before anything is written, so a
  # refused snapshot never leaves an attempt behind. The updated budget is
  # carried on, so the manifest and the key are charged to the same budget as
  # the segments.
  defp fetch_manifest(url, budget, settings) do
    options = transport_options(budget, settings, settings.limits.max_manifest_bytes)

    with {:ok, response, budget} <- HTTP.fetch(url, options),
         {:ok, plan} <- Manifest.parse(response.body, response.effective_url) do
      {:ok, plan, budget}
    else
      {:error, reason, _budget} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  # The single key of the snapshot has to be exactly sixteen bytes. A longer
  # body is refused by the transport's own limit and reported as an invalid
  # key, because a key is not a document.
  defp fetch_key(%Manifest.Plan{encryption: nil}, budget, _settings), do: {:ok, nil, budget}

  defp fetch_key(%Manifest.Plan{encryption: encryption}, budget, settings) do
    options = transport_options(budget, settings, @key_bytes)
    url = URI.to_string(encryption.key_uri)

    case HTTP.fetch(url, options) do
      {:ok, response, budget} -> key_response(response, budget)
      {:error, :response_too_large, _budget} -> {:error, :invalid_key}
      {:error, reason, _budget} -> {:error, reason}
    end
  end

  defp key_response(response, budget) do
    if byte_size(response.body) == @key_bytes do
      {:ok, response.body, budget}
    else
      {:error, :invalid_key}
    end
  end

  defp allocate_attempt(reservation, settings) do
    Storage.allocate_source_attempt(reservation, storage_options(settings))
  end

  defp acquire_media(plan, key, attempt, budget, settings) do
    case open_scratches(attempt, settings) do
      {:ok, scratches} ->
        context = context(plan, key, attempt, budget, scratches, settings)

        result =
          try do
            acquire_recording(plan, context)
          catch
            kind, _reason when kind in [:error, :throw] -> {:error, :acquisition_failed, context}
          after
            close_scratches(scratches)
          end

        case result do
          {:ok, reference} -> {:ok, reference}
          {:error, reason, context} -> failed_attempt(context, reason)
        end

      {:error, reason} ->
        discard_empty_attempt(attempt, settings)
        {:error, reason}
    end
  end

  # The recording is acquired, checked, remuxed and finished. Every step
  # that can fail reports the ownership state of the attempt, so the cleanup
  # removes exactly the files this acquisition created.
  defp acquire_recording(plan, context) do
    with {:ok, context} <- acquire_segments(plan.segments, context),
         {:ok, context} <- build_source(context) do
      finish_recording(context)
    end
  end

  defp finish_recording(context) do
    with :ok <- remove_scratches(context),
         {:ok, reference} <- finish_source(context),
         :ok <- check_deadline(context.budget) do
      {:ok, reference}
    else
      {:error, reason} -> {:error, reason, context}
    end
  end

  defp context(plan, key, attempt, budget, scratches, settings) do
    %{
      attempt: attempt,
      budget: budget,
      bytes: 0,
      declared_duration: plan.total_duration,
      encryption: plan.encryption,
      format: nil,
      key: key,
      output: nil,
      output_created: false,
      duration: nil,
      scratches: scratches,
      settings: settings,
      shape: nil
    }
  end

  # The scratch files are created exclusively, so a file that already exists
  # is never adopted and never removed by the producer.
  defp open_scratches(attempt, settings) do
    options = storage_options(settings)

    with {:ok, segment} <- Storage.create_source_scratch(attempt, @segment_scratch_name, options) do
      open_assembled_scratch(segment, attempt, options)
    end
  end

  defp open_assembled_scratch(segment, attempt, options) do
    case Storage.create_source_scratch(attempt, @assembled_scratch_name, options) do
      {:ok, assembled} -> {:ok, %{segment: segment, assembled: assembled}}
      {:error, reason} -> refuse_assembled_scratch(segment, attempt, options, reason)
    end
  end

  # The scratch that was created before the refused one is closed and removed
  # again, so a refused scratch leaves no owned file and no open descriptor
  # behind.
  defp refuse_assembled_scratch(segment, attempt, options, reason) do
    close_quietly(segment.file)
    _removed = Storage.discard_source_scratch(attempt, segment, options)
    {:error, reason}
  end

  # Every segment is acquired, checked and assembled before the next one is
  # requested. A segment that is empty, foreign or corrupt fails the whole
  # acquisition instead of disappearing into the assembled recording.
  defp acquire_segments([], context), do: {:ok, context}

  defp acquire_segments([segment | rest], context) do
    with {:ok, bytes, budget} <- fetch_segment(segment, context),
         :ok <- check_deadline(budget),
         {:ok, shape} <- validate_segment(bytes, context),
         {:ok, context} <- assemble_segment(bytes, context) do
      acquire_segments(rest, %{context | budget: budget, shape: shape})
    else
      {:error, reason} -> {:error, reason, context}
    end
  end

  defp fetch_segment(segment, context) do
    settings = context.settings
    options = transport_options(context.budget, settings, settings.limits.max_segment_bytes)
    url = URI.to_string(segment.uri)

    with {:ok, response, budget} <- HTTP.fetch(url, options),
         {:ok, bytes} <- decrypt_segment(response.body, context.encryption, context.key) do
      {:ok, bytes, budget}
    else
      {:error, reason, _budget} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  # An unencrypted segment is used as it was received. An encrypted segment
  # has to be a whole number of AES blocks and has to carry a valid padding.
  defp decrypt_segment(body, nil, _key), do: {:ok, body}

  defp decrypt_segment(body, encryption, key) do
    cond do
      byte_size(body) == 0 -> {:error, :malformed_segment}
      rem(byte_size(body), @aes_block_bytes) != 0 -> {:error, :malformed_segment}
      true -> aes_decrypt(body, key, encryption.iv)
    end
  end

  defp aes_decrypt(body, key, iv) do
    case :crypto.crypto_one_time(:aes_128_cbc, key, iv, body, padding: :none, encrypt: false) do
      plain when is_binary(plain) -> strip_padding(plain)
      _other -> {:error, :decryption_failed}
    end
  rescue
    _error -> {:error, :decryption_failed}
  end

  # The padding is checked here instead of being trusted from the cipher, so
  # a wrong key is refused instead of decrypting into plausible garbage.
  defp strip_padding(plain) do
    size = byte_size(plain)
    pad = :binary.last(plain)

    if pad >= 1 and pad <= 16 and
         :binary.part(plain, size - pad, pad) == :binary.copy(<<pad>>, pad) do
      {:ok, :binary.part(plain, 0, size - pad)}
    else
      {:error, :decryption_failed}
    end
  end

  # A segment is checked on its own before it is assembled: it has to be a
  # supported MPEG-TS recording with exactly one supported audio stream, and
  # it has to decode completely.
  defp validate_segment(bytes, context) do
    with :ok <- write_segment(bytes, context),
         {:ok, shape} <- probe_segment(context),
         :ok <- decode_segment(context),
         :ok <- check_shape(shape, context.shape) do
      {:ok, shape}
    end
  end

  defp write_segment(bytes, context) do
    with :ok <- truncate(context.scratches.segment.file),
         :ok <- IO.binwrite(context.scratches.segment.file, bytes) do
      :ok
    else
      _failed -> {:error, :write_failed}
    end
  end

  # The file is truncated at its current position, so the position is moved
  # to the beginning first and the segment cannot keep the bytes of the
  # segment before it.
  defp truncate(file) do
    with {:ok, _position} <- :file.position(file, :bof),
         :ok <- :file.truncate(file) do
      :ok
    else
      _failed -> {:error, :write_failed}
    end
  end

  # The payload shape is narrow: exactly one audio stream with a supported
  # codec. A second stream is refused instead of being dropped unnoticed.
  defp probe_segment(context) do
    path = context.scratches.segment.path

    with {:ok, executable} <- executable(context.settings, :ffprobe),
         {:ok, output} <-
           Runner.run(
             executable,
             probe_arguments(path),
             runner_options(context.settings, context.budget)
           ),
         {:ok, data} <- Jason.decode(output.stdout) do
      segment_shape(data)
    else
      {:error, :timeout} -> {:error, :timeout}
      {:error, :command_failed} -> {:error, :invalid_segment}
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _other -> {:error, :invalid_segment}
    end
  end

  defp segment_shape(data) do
    case Map.get(data, "streams") do
      [stream] -> stream_shape(stream)
      _other -> {:error, :unsupported_payload}
    end
  end

  defp stream_shape(%{"codec_type" => "audio", "codec_name" => codec} = stream) do
    with {:ok, rate} <- positive_integer(Map.get(stream, "sample_rate")),
         {:ok, channels} <- positive_integer(Map.get(stream, "channels")) do
      case codec do
        "mp3" -> {:ok, %{codec: codec, sample_rate: rate, channels: channels}}
        "aac" -> {:ok, %{codec: codec, sample_rate: rate, channels: channels}}
        _other -> {:error, :unsupported_codec}
      end
    else
      _other -> {:error, :unsupported_payload}
    end
  end

  defp stream_shape(_stream), do: {:error, :unsupported_payload}

  defp positive_integer(value) when is_integer(value) and value > 0, do: {:ok, value}

  defp positive_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} when number > 0 -> {:ok, number}
      _other -> {:error, :unsupported_payload}
    end
  end

  defp positive_integer(_value), do: {:error, :unsupported_payload}

  # Every segment of one recording has to carry the same audio stream.
  defp check_shape(_shape, nil), do: :ok
  defp check_shape(shape, shape), do: :ok
  defp check_shape(_shape, _expected), do: {:error, :inconsistent_segments}

  defp decode_segment(context) do
    path = context.scratches.segment.path

    with {:ok, executable} <- executable(context.settings, :ffmpeg),
         {:ok, result} <-
           Runner.run(
             executable,
             decode_arguments(path),
             runner_options(context.settings, context.budget)
           ),
         true <- clean_diagnostics?(result.stderr) do
      :ok
    else
      false -> {:error, :invalid_segment}
      {:error, :timeout} -> {:error, :timeout}
      {:error, :command_failed} -> {:error, :invalid_segment}
      {:error, reason} -> {:error, reason}
    end
  end

  # The assembled recording stays inside the source limit. The limit is
  # checked before a segment is appended, so the assembled file never grows
  # past it.
  defp assemble_segment(bytes, context) do
    limit = context.settings.limits.max_source_bytes

    if context.bytes + byte_size(bytes) > limit do
      {:error, :source_too_large}
    else
      case IO.binwrite(context.scratches.assembled.file, bytes) do
        :ok -> {:ok, %{context | bytes: context.bytes + byte_size(bytes)}}
        _write_error -> {:error, :write_failed}
      end
    end
  end

  # The acquired recording is remuxed into the container of its codec. No
  # audio is re-encoded, so no lossy intermediate exists.
  defp build_source(context) do
    with :ok <- check_deadline(context.budget),
         {:ok, format} <- source_format(context.shape) do
      remux_and_verify(context, format)
    else
      {:error, reason} -> {:error, reason, context}
    end
  end

  defp remux_and_verify(context, format) do
    case remux(context, format) do
      {:ok, output, context} ->
        case verify_output(output, format, context) do
          {:ok, duration} -> {:ok, %{context | duration: duration}}
          {:error, reason} -> {:error, reason, context}
        end

      {:error, reason, context} ->
        {:error, reason, context}
    end
  end

  defp source_format(%{codec: "mp3"}), do: {:ok, :mp3}
  defp source_format(%{codec: "aac"}), do: {:ok, :m4a}
  defp source_format(_shape), do: {:error, :unsupported_payload}

  # The output of the remux belongs to this acquisition: its path was absent
  # before the remux, so a file that is there afterwards is the one this
  # acquisition created. A path that was already occupied is refused and
  # never becomes owned, so the file that was already there survives.
  defp remux(context, format) do
    scratch = context.scratches.assembled.path
    output = Path.join(context.attempt.absolute_directory, "source." <> extension(format))

    case absent_output(output) do
      :ok ->
        owned = %{context | format: format, output: output}

        case run_remux(scratch, output, format, context) do
          :ok -> {:ok, output, %{owned | output_created: owned_output?(output)}}
          {:error, reason} -> {:error, reason, %{owned | output_created: owned_output?(output)}}
        end

      {:error, reason} ->
        {:error, reason, context}
    end
  end

  defp run_remux(scratch, output, format, context) do
    with {:ok, executable} <- executable(context.settings, :ffmpeg),
         {:ok, _result} <-
           Runner.run(
             executable,
             remux_arguments(scratch, output, format, context.settings.limits.max_source_bytes),
             runner_options(context.settings, context.budget)
           ),
         :ok <- written_output(output),
         :ok <- bounded_output(output, context.settings.limits.max_source_bytes) do
      :ok
    else
      {:error, :timeout} -> {:error, :timeout}
      {:error, :command_failed} -> {:error, :remux_failed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp absent_output(path) do
    case File.lstat(path) do
      {:error, :enoent} -> :ok
      _existing_output -> {:error, :remux_failed}
    end
  end

  defp written_output(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> :ok
      _missing_output -> {:error, :remux_failed}
    end
  end

  # The file at the output path is the one this acquisition created when the
  # path was absent before the remux.
  defp owned_output?(path) do
    match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))
  end

  # The remux writes through a file size cap of its own, so a source that
  # would grow past the limit is cut short instead of filling the disk. A
  # source that reached the cap is refused here, and a truncated source is
  # refused by the decode and the duration check below.
  defp bounded_output(path, limit) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} when size >= limit -> {:error, :source_too_large}
      {:ok, %File.Stat{size: size}} when size > 0 -> :ok
      _missing_output -> {:error, :remux_failed}
    end
  end

  # The finished source is decoded completely before it is accepted, and its
  # decoded duration has to be plausible against the declared duration of the
  # snapshot.
  defp verify_output(output, format, context) do
    with {:ok, executable} <- executable(context.settings, :ffmpeg),
         {:ok, result} <-
           Runner.run(
             executable,
             verify_arguments(output, format),
             runner_options(context.settings, context.budget)
           ),
         true <- clean_diagnostics?(result.stderr),
         {:ok, duration} <- decoded_duration(result.stderr),
         {:ok, _duration} <- check_duration(duration, context.declared_duration) do
      {:ok, duration}
    else
      false -> {:error, :decode_failed}
      {:error, :timeout} -> {:error, :timeout}
      {:error, :command_failed} -> {:error, :decode_failed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp check_duration(duration, declared) do
    tolerance = max(@duration_absolute_tolerance, @duration_relative_tolerance * declared)

    if duration > 0 and abs(duration - declared) <= tolerance do
      {:ok, duration}
    else
      {:error, :duration_mismatch}
    end
  end

  # A clean decode writes only progress blocks to the diagnostic stream, so
  # any other line is an FFmpeg error and the decode did not complete.
  defp clean_diagnostics?(stderr) do
    stderr
    |> String.split("\n", trim: true)
    |> Enum.all?(&Regex.match?(~r/^[a-z_]+=/, &1))
  end

  # The decoded duration is the last output timestamp FFmpeg reported. It
  # describes the audio that was really decoded.
  defp decoded_duration(stderr) do
    matches = Regex.scan(~r/^out_time_us=(\d+)$/m, stderr)

    case List.last(matches) do
      [_match, value] ->
        case Integer.parse(value) do
          {microseconds, ""} when microseconds > 0 -> {:ok, microseconds / 1_000_000}
          _other -> {:error, :decode_failed}
        end

      nil ->
        {:error, :decode_failed}
    end
  end

  # The source is finished through the storage path, with the probe of the
  # storage path bound to the time that is left.
  defp finish_source(context) do
    with :ok <- check_deadline(context.budget) do
      Storage.finish_source_attempt(context.attempt, context.format, finish_options(context))
    end
  end

  # The scratch is removed before the source is finished, so the attempt
  # holds nothing but its source. A refused removal fails the acquisition
  # instead of being ignored.
  defp remove_scratches(context) do
    remove_owned_scratches(context.scratches, context.attempt, context.settings)
  end

  defp remove_owned_scratches(scratches, attempt, settings) do
    options = storage_options(settings)

    Enum.reduce_while(
      [scratches.segment, scratches.assembled],
      :ok,
      fn scratch, result ->
        case Storage.discard_source_scratch(attempt, scratch, options) do
          :ok -> {:cont, result}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end
    )
  end

  defp close_scratches(scratches) do
    Enum.each([scratches.segment, scratches.assembled], &close_quietly(&1.file))
  end

  defp close_quietly(file) do
    File.close(file)
    :ok
  rescue
    _error -> :ok
  end

  # A failed acquisition keeps its primary reason. The scratch and the source
  # this acquisition created are removed, the reservation and every sibling
  # attempt stay. A file that this acquisition did not create is never
  # removed.
  defp failed_attempt(context, reason) do
    case remove_owned_scratches(context.scratches, context.attempt, context.settings) do
      :ok -> :ok
      {:error, cleanup_reason} -> log_cleanup(context.attempt, cleanup_reason)
    end

    cleanup_attempt(context)
    {:error, reason}
  end

  # Only a source that this acquisition created is removed. Without one, the
  # attempt directory is removed only when it holds no file at all, so a file
  # that was already there survives.
  defp cleanup_attempt(context) do
    options = storage_options(context.settings)

    result =
      if context.output_created do
        Storage.discard_source_attempt(context.attempt, context.format, options)
      else
        Storage.discard_empty_source_attempt(context.attempt, options)
      end

    case result do
      :ok -> :ok
      {:error, reason} -> log_cleanup(context.attempt, reason)
    end
  end

  # An attempt that never held a source of this acquisition is removed only
  # when it is empty.
  defp discard_empty_attempt(attempt, settings) do
    case Storage.discard_empty_source_attempt(attempt, storage_options(settings)) do
      :ok -> :ok
      {:error, reason} -> log_cleanup(attempt, reason)
    end
  end

  defp log_cleanup(attempt, reason) do
    Logger.warning(
      "hls_cleanup_failed event=hls_cleanup_failed id=#{attempt.audiobook_id} operation=discard reason=#{reason}"
    )

    :ok
  end

  defp probe_arguments(path) do
    [
      "-hide_banner",
      "-v",
      "warning",
      "-protocol_whitelist",
      "file",
      "-f",
      "mpegts",
      "-show_entries",
      "stream=codec_type,codec_name,sample_rate,channels",
      "-of",
      "json",
      path
    ]
  end

  defp decode_arguments(path) do
    [
      "-hide_banner",
      "-nostdin",
      "-v",
      "error",
      "-xerror",
      "-protocol_whitelist",
      "file",
      "-f",
      "mpegts",
      "-i",
      path,
      "-f",
      "null",
      "-"
    ]
  end

  defp remux_arguments(scratch, output, format, limit) do
    [
      "-hide_banner",
      "-nostdin",
      "-v",
      "error",
      "-n",
      "-protocol_whitelist",
      "file",
      "-f",
      "mpegts",
      "-i",
      scratch
    ] ++
      [
        "-map",
        "0:a:0",
        "-map_metadata",
        "0",
        "-map_chapters",
        "0",
        "-c:a",
        "copy",
        "-fs",
        Integer.to_string(limit),
        "-f",
        muxer(format),
        output
      ]
  end

  # Every input pass permits only local files and forces the demuxer of the
  # finished source. A MOV input additionally disables its external data
  # references and absolute-path aliases before the input flag.
  defp verify_arguments(path, format) do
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
    ] ++ input_arguments(path, format) ++ ["-f", "null", "-"]
  end

  defp input_arguments(path, :mp3), do: ["-protocol_whitelist", "file", "-f", "mp3", "-i", path]

  defp input_arguments(path, :m4a) do
    [
      "-protocol_whitelist",
      "file",
      "-f",
      "mov",
      "-enable_drefs",
      "0",
      "-use_absolute_path",
      "0",
      "-i",
      path
    ]
  end

  defp muxer(:mp3), do: "mp3"
  defp muxer(:m4a), do: "ipod"

  defp extension(:mp3), do: "mp3"
  defp extension(:m4a), do: "m4a"

  defp executable(settings, name) do
    case Map.fetch(settings.executables, name) do
      {:ok, executable} when is_binary(executable) -> {:ok, executable}
      _missing -> {:error, :executable_not_found}
    end
  end

  # The local work shares the overall acquisition deadline, so a local step
  # can never outlive the acquisition.
  defp runner_options(settings, budget) do
    [
      timeout: max(min(settings.limits.timeout, remaining_ms(budget)), 1),
      output_limit: settings.limits.output_limit,
      diagnostic_limit: settings.limits.diagnostic_limit
    ]
  end

  defp check_deadline(budget) do
    if remaining_ms(budget) <= 0 do
      {:error, :acquisition_timeout}
    else
      :ok
    end
  end

  defp remaining_ms(budget) do
    budget.started_at + budget.overall_timeout_ms - now_ms()
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp transport_options(budget, settings, max_body_bytes) do
    [
      budget: budget,
      max_body_bytes: max_body_bytes,
      max_redirects: settings.max_redirects,
      idle_timeout_ms: settings.idle_timeout_ms,
      request_timeout_ms: settings.request_timeout_ms,
      dns_resolver: settings.dns_resolver,
      allowed_addresses: settings.allowed_addresses,
      trusted_certificates: settings.trusted_certificates
    ]
  end

  defp storage_options(settings) do
    Keyword.put(settings.storage_opts, :root, settings.root)
  end

  # The probe of the storage path is bound to the absolute deadline of the
  # acquisition and to the configured timeout of one invocation, so its two
  # invocations cannot share a single timeout and the finishing of the source
  # cannot outlive the acquisition. A tighter timeout of the probe itself
  # wins over the configured one.
  defp finish_options(context) do
    options = storage_options(context.settings)
    probe = Keyword.get(options, :probe, [])
    deadline = context.budget.started_at + context.budget.overall_timeout_ms
    configured = context.settings.limits.timeout
    timeout = min(configured, Keyword.get(probe, :timeout, configured))

    Keyword.put(
      options,
      :probe,
      Keyword.merge(probe, timeout: timeout, absolute_deadline_ms: deadline)
    )
  end

  defp settings(opts) do
    with {:ok, root} <- storage_root(opts),
         {:ok, limits} <- limits(opts),
         {:ok, budget} <- budget_settings(opts),
         {:ok, controls} <- transport_controls(opts),
         {:ok, executables} <- executables(opts) do
      settings = %{
        root: root,
        limits: limits,
        budget: budget,
        executables: executables,
        dns_resolver: Keyword.get(opts, :dns_resolver, &Destination.system_resolver/2),
        allowed_addresses: Keyword.get(opts, :allowed_addresses, []),
        trusted_certificates: Keyword.get(opts, :trusted_certificates),
        storage_opts: Keyword.get(opts, :storage_opts, [])
      }

      {:ok, Map.merge(settings, controls)}
    end
  end

  defp storage_root(opts) do
    case Keyword.get(opts, :root) do
      root when is_binary(root) and root != "" ->
        if Path.type(root) == :absolute do
          {:ok, Path.expand(root)}
        else
          {:error, :storage_not_configured}
        end

      _missing ->
        {:error, :storage_not_configured}
    end
  end

  # Every setting has to be a finite positive integer. A setting that is not
  # enforceable is refused instead of being ignored.
  defp limits(opts) do
    with {:ok, manifest} <- positive_integer(opts, :max_manifest_bytes, @max_manifest_bytes),
         {:ok, segment} <- positive_integer(opts, :max_segment_bytes, @max_segment_bytes),
         {:ok, source} <- positive_integer(opts, :max_source_bytes, @default_max_source_bytes),
         {:ok, timeout} <- positive_integer(opts, :timeout, @default_timeout),
         {:ok, output} <- positive_integer(opts, :output_limit, @default_output_limit),
         {:ok, diagnostic} <- positive_integer(opts, :diagnostic_limit, @default_diagnostic_limit) do
      {:ok,
       %{
         max_manifest_bytes: manifest,
         max_segment_bytes: segment,
         max_source_bytes: source,
         timeout: timeout,
         output_limit: output,
         diagnostic_limit: diagnostic
       }}
    end
  end

  defp budget_settings(opts) do
    budget = Keyword.get(opts, :budget, [])

    with {:ok, requests} <- positive_integer(budget, :max_requests, @default_max_requests),
         {:ok, bytes} <- positive_integer(budget, :max_bytes, @default_max_bytes),
         {:ok, overall} <-
           positive_integer(budget, :overall_timeout_ms, @default_overall_timeout_ms) do
      {:ok, max_requests: requests, max_bytes: bytes, overall_timeout_ms: overall}
    end
  end

  # The transport controls of a request are validated here, so a control that
  # is not enforceable is refused instead of being ignored.
  defp transport_controls(opts) do
    with {:ok, idle} <- positive_integer(opts, :idle_timeout_ms, @default_idle_timeout_ms),
         {:ok, request} <-
           positive_integer(opts, :request_timeout_ms, @default_request_timeout_ms),
         {:ok, redirects} <- positive_integer(opts, :max_redirects, @default_max_redirects) do
      {:ok, %{idle_timeout_ms: idle, request_timeout_ms: request, max_redirects: redirects}}
    end
  end

  defp positive_integer(options, name, default) do
    case Keyword.get(options, name, default) do
      value when is_integer(value) and value > 0 -> {:ok, value}
      _invalid -> {:error, :invalid_limit}
    end
  end

  defp executables(opts) do
    with {:ok, ffmpeg} <- executable_option(opts, :ffmpeg, "ffmpeg"),
         {:ok, ffprobe} <- executable_option(opts, :ffprobe, "ffprobe") do
      {:ok, %{ffmpeg: ffmpeg, ffprobe: ffprobe}}
    end
  end

  defp executable_option(opts, name, default) do
    case Keyword.get(opts, name, System.find_executable(default)) do
      executable when is_binary(executable) -> {:ok, executable}
      _missing -> {:error, :executable_not_found}
    end
  end
end
