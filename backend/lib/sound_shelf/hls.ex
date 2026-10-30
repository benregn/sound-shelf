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

  The acquired media has to be MPEG-TS carrying MP3 or AAC audio. The
  container and the codec are probed, never assumed from a file name: MP3
  becomes an MP3 source and AAC becomes an AAC/M4A source. Any other codec
  fails clearly.

  ## Budgets and limits

  One shared transport budget covers the manifest, the key, every segment and
  every redirect hop. The overall acquisition deadline covers the local file
  work, the probe, the remux and the verification as well, so a slow local
  step cannot outlive the acquisition.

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
  really carries, and it infers none. The supported MPEG-TS shape of the
  observed recording carries no chapters, no artwork and no usable tags, so
  a supported recording transfers none of them. That is a limitation of the
  source format, not a silent waiver.

  Artwork is not retained: the producer copies the audio stream only. The
  entered title and author are applied by the separate preparation step,
  `SoundShelf.Media.prepare_source/3`.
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
  @default_overall_timeout_ms 14_400_000

  # The acquired recording has to be plausible against the declared duration
  # of the snapshot. MPEG-TS timing and AAC framing move the decoded duration
  # by a fraction of a second, so the bound is one second or one percent.
  @duration_absolute_tolerance 1.0
  @duration_relative_tolerance 0.01

  # The scratch file holds the acquired MPEG-TS recording until it is remuxed.
  # It lives inside the owned attempt directory, so it is private and owned.
  @scratch_basename "input.ts"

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
  acquisition, the transport settings of a controlled test destination and
  the `storage_opts` of the storage path.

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
    scratch = Path.join(attempt.absolute_directory, @scratch_basename)

    case open_scratch(scratch) do
      {:ok, file} ->
        collected = collect_segments(plan, key, file, budget, settings)
        closed = close_scratch(file)

        case {collected, closed} do
          {{:ok, budget}, :ok} ->
            build_source(plan, scratch, attempt, budget, settings)

          {{:error, reason}, _closed} ->
            failed_attempt(attempt, scratch, nil, reason, settings)

          {_collected, {:error, reason}} ->
            failed_attempt(attempt, scratch, nil, reason, settings)
        end

      {:error, reason} ->
        failed_attempt(attempt, scratch, nil, reason, settings)
    end
  end

  # The segments are acquired one after another and appended to the scratch
  # file, so only one segment is held in memory at a time. A whole recording
  # is never loaded.
  defp collect_segments(plan, key, file, budget, settings) do
    Enum.reduce_while(plan.segments, {:ok, budget}, fn segment, {:ok, budget} ->
      case fetch_segment(segment, plan.encryption, key, budget, settings) do
        {:ok, bytes, budget} -> write_segment(file, bytes, budget)
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp write_segment(file, bytes, budget) do
    case IO.binwrite(file, bytes) do
      :ok -> {:cont, {:ok, budget}}
      _write_error -> {:halt, {:error, :write_failed}}
    end
  end

  defp fetch_segment(segment, encryption, key, budget, settings) do
    options = transport_options(budget, settings, settings.limits.max_segment_bytes)
    url = URI.to_string(segment.uri)

    with {:ok, response, budget} <- HTTP.fetch(url, options),
         {:ok, bytes} <- decrypt_segment(response.body, encryption, key) do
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

  defp open_scratch(path) do
    case File.open(path, [:write, :binary, :exclusive]) do
      {:ok, file} ->
        case File.chmod(path, 0o600) do
          :ok ->
            {:ok, file}

          _chmod_error ->
            _closed = close_scratch(file)
            {:error, :scratch_failed}
        end

      _open_error ->
        {:error, :scratch_failed}
    end
  end

  defp close_scratch(file) do
    case File.close(file) do
      :ok -> :ok
      _close_error -> {:error, :write_failed}
    end
  end

  # The acquired recording is probed with the forced MPEG-TS demuxer, so the
  # codec is a fact about the bytes and not a guess.
  defp build_source(plan, scratch, attempt, budget, settings) do
    case check_deadline(budget) do
      :ok ->
        case probe_input(scratch, budget, settings) do
          {:ok, format} -> produce(plan, scratch, attempt, format, budget, settings)
          {:error, reason} -> failed_attempt(attempt, scratch, nil, reason, settings)
        end

      {:error, reason} ->
        failed_attempt(attempt, scratch, nil, reason, settings)
    end
  end

  defp probe_input(scratch, budget, settings) do
    with {:ok, executable} <- executable(settings, :ffprobe),
         {:ok, output} <-
           Runner.run(executable, probe_arguments(scratch), runner_options(settings, budget)),
         {:ok, data} <- Jason.decode(output.stdout) do
      audio_codec(data)
    else
      {:error, :timeout} -> {:error, :timeout}
      {:error, :command_failed} -> {:error, :invalid_media}
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _other -> {:error, :invalid_media}
    end
  end

  defp audio_codec(data) do
    streams = Map.get(data, "streams", [])

    case Enum.find(streams, &(&1["codec_type"] == "audio")) do
      nil -> {:error, :unsupported_codec}
      stream -> codec_format(stream["codec_name"])
    end
  end

  defp codec_format("mp3"), do: {:ok, :mp3}
  defp codec_format("aac"), do: {:ok, :m4a}
  defp codec_format(_codec), do: {:error, :unsupported_codec}

  # The remux copies the acquired stream into the container of its codec. No
  # audio is re-encoded, so no lossy intermediate exists.
  defp produce(plan, scratch, attempt, format, budget, settings) do
    case check_deadline(budget) do
      :ok ->
        case remux(scratch, attempt, format, budget, settings) do
          {:ok, output} -> verify_source(plan, output, format, attempt, scratch, budget, settings)
          {:error, reason} -> failed_attempt(attempt, scratch, format, reason, settings)
        end

      {:error, reason} ->
        failed_attempt(attempt, scratch, format, reason, settings)
    end
  end

  defp remux(scratch, attempt, format, budget, settings) do
    output = Path.join(attempt.absolute_directory, "source." <> extension(format))

    with :ok <- absent_output(output),
         {:ok, executable} <- executable(settings, :ffmpeg),
         {:ok, _result} <-
           Runner.run(
             executable,
             remux_arguments(scratch, output, format),
             runner_options(settings, budget)
           ),
         :ok <- written_output(output) do
      {:ok, output}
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

  # The finished source is decoded completely before it is accepted, and its
  # decoded duration has to be plausible against the declared duration of the
  # snapshot.
  defp verify_source(plan, output, format, attempt, scratch, budget, settings) do
    case check_deadline(budget) do
      :ok ->
        case verify_output(output, format, plan, budget, settings) do
          {:ok, duration} ->
            complete_source(attempt, scratch, format, duration, settings)

          {:error, reason} ->
            failed_attempt(attempt, scratch, format, reason, settings)
        end

      {:error, reason} ->
        failed_attempt(attempt, scratch, format, reason, settings)
    end
  end

  defp verify_output(output, format, plan, budget, settings) do
    with {:ok, executable} <- executable(settings, :ffmpeg),
         {:ok, result} <-
           Runner.run(
             executable,
             verify_arguments(output, format),
             runner_options(settings, budget)
           ),
         true <- clean_diagnostics?(result.stderr),
         {:ok, duration} <- decoded_duration(result.stderr) do
      check_duration(duration, plan.total_duration)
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

  defp complete_source(attempt, scratch, format, duration, settings) do
    remove_scratch(scratch, attempt)

    case Storage.finish_source_attempt(attempt, format, storage_options(settings)) do
      {:ok, reference} ->
        Logger.info("hls_acquired event=hls_acquired id=#{attempt.audiobook_id} format=#{format} duration=#{duration}")

        {:ok, reference}

      {:error, reason} ->
        discard_attempt(attempt, format, settings)
        {:error, reason}
    end
  end

  # A failed acquisition keeps its primary reason. The scratch and the failed
  # source are removed, the reservation and every sibling attempt stay.
  defp failed_attempt(attempt, scratch, format, reason, settings) do
    remove_scratch(scratch, attempt)
    discard_attempt(attempt, format, settings)
    {:error, reason}
  end

  defp remove_scratch(scratch, attempt) do
    case File.rm(scratch) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      _remove_error -> log_cleanup(attempt, :scratch)
    end
  end

  # The attempt is removed only when it holds no other file. The storage
  # path knows which files it owns, so an unexpected file is left in place
  # and the cleanup is reported as refused.
  defp discard_attempt(attempt, format, settings) do
    formats = if format, do: [format], else: [:mp3, :m4a]

    result =
      Enum.reduce_while(formats, :ok, fn candidate, _result ->
        case Storage.discard_source_attempt(attempt, candidate, storage_options(settings)) do
          :ok -> {:halt, :ok}
          {:error, :unexpected_files} -> {:cont, {:error, :unexpected_files}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    case result do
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
      "stream=codec_type,codec_name",
      "-of",
      "json",
      path
    ]
  end

  defp remux_arguments(scratch, output, format) do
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
      dns_resolver: settings.dns_resolver,
      allowed_addresses: settings.allowed_addresses,
      trusted_certificates: settings.trusted_certificates
    ]
  end

  defp storage_options(settings) do
    Keyword.put(settings.storage_opts, :root, settings.root)
  end

  defp settings(opts) do
    with {:ok, root} <- storage_root(opts),
         {:ok, limits} <- limits(opts),
         {:ok, budget} <- budget_settings(opts),
         {:ok, executables} <- executables(opts) do
      {:ok,
       %{
         root: root,
         limits: limits,
         budget: budget,
         executables: executables,
         dns_resolver: Keyword.get(opts, :dns_resolver, &Destination.system_resolver/2),
         allowed_addresses: Keyword.get(opts, :allowed_addresses, []),
         trusted_certificates: Keyword.get(opts, :trusted_certificates),
         storage_opts: Keyword.get(opts, :storage_opts, [])
       }}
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
         {:ok, timeout} <- positive_integer(opts, :timeout, @default_timeout),
         {:ok, output} <- positive_integer(opts, :output_limit, @default_output_limit),
         {:ok, diagnostic} <- positive_integer(opts, :diagnostic_limit, @default_diagnostic_limit) do
      {:ok,
       %{
         max_manifest_bytes: manifest,
         max_segment_bytes: segment,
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
