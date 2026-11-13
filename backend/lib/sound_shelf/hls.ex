defmodule SoundShelf.HLS do
  @moduledoc """
  Standalone producer for one completed HLS recording.

  The producer acquires the recording with `SoundShelf.HLS.Client`, writes the
  acquired segments into one owned local scratch file, probes that file for
  its audio codec and remuxes it into the fixed source name of an owned
  source attempt. The finished source is completed through the existing
  storage path.

  It is DB-free. It creates no resource, no job and no endpoint, it publishes
  nothing and it never marks anything ready. Its only durable effect is one
  owned source file beneath an existing reservation, reached through the
  existing storage path: `allocate_source_attempt/2` -> one fixed complete
  source -> `finish_source_attempt/3`.

  ## Supported subset

  Only the shape of the observed recording is supported: a completed media
  playlist with an end list and at most one identity AES-128 key with an
  explicit IV. The observed recording is a version 3 playlist; the version
  itself is not enforced. Every other shape that affects the acquisition is
  refused by `SoundShelf.HLS.Client` instead of being ignored.

  The acquired media has to be MPEG-TS carrying exactly one MP3 or AAC audio
  stream. The codec and the container are facts about the bytes, never a
  guess from a file name.

  ## Local work

  The scratch file and the two local invocations are ordinary: one exclusive
  `File.open/2` for the scratch, one restricted FFprobe pass for the codec
  and one restricted FFmpeg stream copy into the source. The FFmpeg and
  FFprobe invocations use argument arrays, a null stdin, the forced local
  demuxer and the local `file` protocol only, so no remote manifest, key or
  segment reference ever reaches them.

  No audio is re-encoded, so no lossy intermediate exists.

  ## Results and diagnostics

  The successful result is the existing neutral source reference of
  `SoundShelf.Storage`, a `SoundShelf.Storage.Source`: the generated
  identity, the storage directory and the relative source path. It carries
  no absolute path.

  The error reasons are plain atoms, or a status tuple for an ordinary HTTP
  error status. They never contain a URL, a host, a key, a token, a path or
  a raw diagnostic, so they are safe to record.

  ## Metadata, chapters and artwork

  The producer copies the metadata and the chapters the acquired recording
  carries and it infers none. The supported MPEG-TS shape of the observed
  recording carries no chapters, no artwork and no usable tags, so a
  supported recording transfers none of them. The entered title and author
  are applied by the separate preparation step,
  `SoundShelf.Media.prepare_source/3`.
  """

  alias SoundShelf.Audio
  alias SoundShelf.HLS.Client
  alias SoundShelf.Storage

  require Logger

  # The one owned scratch file of the attempt.
  @scratch_name "input.ts"

  # The timeout of one local invocation. It is generous, because a long
  # recording is remuxed in one pass.
  @default_timeout 6 * 60 * 60 * 1_000
  @default_output_limit 1_048_576
  @default_diagnostic_limit 262_144

  @typedoc "A safe acquisition failure reason."
  @type reason :: atom() | {:http_error, non_neg_integer()}

  @doc """
  Acquires one completed HLS recording into an owned local source.

  `reservation` is a trusted reservation reference from
  `SoundShelf.Storage.reserve_audiobook/2` and `url` is the playlist URL.
  The caller supplies the URL only: no path, no file name, no codec choice
  and no technical override.

  The remaining options are trusted application settings: the storage `root`,
  the local `ffmpeg` and `ffprobe` executables, the `timeout` of one local
  invocation and the `storage_opts` of the storage path.

  The result is the existing neutral `SoundShelf.Storage.Source` reference.
  A failure removes the owned scratch and the failed source, keeps the
  reservation and every sibling attempt, and returns the primary reason
  even when the cleanup itself is refused.
  """
  @spec acquire(map(), String.t(), keyword()) ::
          {:ok, Storage.Source.t()} | {:error, reason()}
  def acquire(reservation, url, opts \\ []) do
    with {:ok, settings} <- settings(opts),
         {:ok, attempt} <- Storage.allocate_source_attempt(reservation, storage_options(settings)) do
      case acquire_source(url, attempt, settings) do
        {:ok, format} -> complete_source(attempt, format, settings)
        {:error, reason} -> {:error, discard_attempt(attempt, settings, reason)}
      end
    end
  end

  # The recording is acquired into one owned scratch file, probed for its
  # codec and remuxed into the fixed source name of the attempt. The scratch
  # is removed before the attempt is finished or discarded, so the attempt
  # holds nothing but its source.
  defp acquire_source(url, attempt, settings) do
    case Client.stream(url) do
      {:ok, stream} -> write_source(stream, attempt, settings)
      {:error, %{reason: reason}} -> {:error, reason}
    end
  end

  # The scratch is created exclusively, so a file that is already there is
  # never adopted and never written to. It is removed again before the
  # attempt is finished or discarded.
  defp write_source(stream, attempt, settings) do
    scratch = Path.join(attempt.absolute_directory, @scratch_name)

    with {:ok, file} <- open_scratch(scratch) do
      copied = copy_segments(stream, file)
      _closed = File.close(file)
      result = build_source(scratch, attempt, settings, copied)
      removal = remove_scratch(scratch)
      scratch_removed(result, removal)
    end
  end

  defp open_scratch(scratch) do
    case File.open(scratch, [:write, :binary, :exclusive]) do
      {:ok, file} ->
        case File.chmod(scratch, 0o600) do
          :ok -> {:ok, file}
          {:error, _reason} -> refuse_scratch(scratch, file)
        end

      {:error, _reason} ->
        {:error, :scratch_failed}
    end
  end

  # A scratch that was created but could not be hardened is closed and
  # removed again, so it leaves no owned file behind.
  defp refuse_scratch(scratch, file) do
    _closed = File.close(file)
    _removed = File.rm(scratch)
    {:error, :scratch_failed}
  end

  # A scratch that cannot be removed fails the acquisition instead of being
  # ignored: the attempt has to hold nothing but its source.
  defp scratch_removed({:error, reason}, _removal), do: {:error, reason}
  defp scratch_removed({:ok, format}, :ok), do: {:ok, format}
  defp scratch_removed({:ok, _format}, {:error, :cleanup_failed}), do: {:error, :cleanup_failed}

  # The segments are written in order. A segment that cannot be acquired
  # fails the whole acquisition instead of disappearing into the recording.
  # A write refusal is an expected failure and returns :write_failed; the
  # named DownloadError carries the segment stage's own bounded reason.
  # Any other raised failure is a bug: it unwinds through acquire, the
  # attempt directory stays behind as owned scratch, and Oban retries
  # with the original stacktrace.
  defp copy_segments(stream, file) do
    Enum.reduce_while(stream, :ok, fn bytes, :ok ->
      case :file.write(file, bytes) do
        :ok -> {:cont, :ok}
        {:error, _reason} -> {:halt, {:error, :write_failed}}
      end
    end)
  rescue
    error in Client.DownloadError -> {:error, error.reason}
  end

  defp build_source(_scratch, _attempt, _settings, {:error, reason}), do: {:error, reason}

  defp build_source(scratch, attempt, settings, :ok) do
    with {:ok, format} <- probe_input(scratch, settings),
         :ok <- remux(scratch, attempt, format, settings) do
      {:ok, format}
    end
  end

  # The codec of the acquired recording is a fact about the bytes. A
  # recording with no single supported audio stream is refused.
  defp probe_input(path, settings) do
    with {:ok, output} <-
           Audio.run(settings.ffprobe, probe_arguments(path), runner_options(settings)),
         {:ok, data} <- Jason.decode(output.stdout),
         {:ok, format} <- audio_format(data) do
      {:ok, format}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _invalid_result -> {:error, :invalid_source}
    end
  end

  defp audio_format(%{"streams" => [stream]}) do
    case Map.get(stream, "codec_type") do
      "audio" -> codec_format(Map.get(stream, "codec_name"))
      _other -> {:error, :unsupported_payload}
    end
  end

  defp audio_format(_data), do: {:error, :unsupported_payload}

  defp codec_format("mp3"), do: {:ok, :mp3}
  defp codec_format("aac"), do: {:ok, :m4a}
  defp codec_format(_codec), do: {:error, :unsupported_codec}

  # The acquired recording is remuxed into the container of its codec. No
  # audio is re-encoded, so no lossy intermediate exists.
  defp remux(scratch, attempt, format, settings) do
    output = Path.join(attempt.absolute_directory, "source." <> extension(format))

    with {:ok, _result} <-
           Audio.run(
             settings.ffmpeg,
             remux_arguments(scratch, output, format),
             runner_options(settings)
           ),
         :ok <- written_output(output) do
      :ok
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _invalid_result -> {:error, :remux_failed}
    end
  end

  defp written_output(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size > 0 -> :ok
      _missing_output -> {:error, :remux_failed}
    end
  end

  # The finished source is completed through the storage path, which probes
  # the actual codec and container of the produced file. A refused completion
  # removes the source this acquisition created.
  defp complete_source(attempt, format, settings) do
    case Storage.finish_source_attempt(attempt, format, storage_options(settings)) do
      {:ok, reference} -> {:ok, reference}
      {:error, reason} -> {:error, discard_attempt(attempt, settings, reason)}
    end
  end

  # A failed acquisition removes the source this acquisition created and the
  # now-empty attempt directory. The reservation and every sibling attempt
  # stay. The primary reason survives a refused cleanup.
  defp discard_attempt(attempt, settings, reason) do
    results =
      Enum.map(
        [:mp3, :m4a],
        &Storage.discard_source_attempt(attempt, &1, storage_options(settings))
      )

    # The final pass decides the outcome of the cleanup. The pass for the
    # format that was not produced can find the attempt directory not empty
    # because the source of the other format is still there; that is the
    # expected refusal of that pass, not a failure of the cleanup. A real
    # failure of the final pass is reported.
    case List.last(results) do
      :ok -> :ok
      {:error, cleanup_reason} -> log_cleanup(attempt, cleanup_reason)
    end

    reason
  end

  # The scratch is only removed when this acquisition created it, so a file
  # that was already there survives.
  defp remove_scratch(path) do
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, _reason} -> {:error, :cleanup_failed}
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
      "error",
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
      scratch,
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

  defp muxer(:mp3), do: "mp3"
  defp muxer(:m4a), do: "ipod"

  defp extension(:mp3), do: "mp3"
  defp extension(:m4a), do: "m4a"

  defp runner_options(settings) do
    [
      timeout: settings.timeout,
      output_limit: @default_output_limit,
      diagnostic_limit: @default_diagnostic_limit
    ]
  end

  defp settings(opts) do
    with {:ok, root} <- storage_root(opts),
         {:ok, ffmpeg} <- executable_option(opts, :ffmpeg, "ffmpeg"),
         {:ok, ffprobe} <- executable_option(opts, :ffprobe, "ffprobe"),
         {:ok, timeout} <- positive_integer(opts, :timeout, @default_timeout) do
      {:ok,
       %{
         root: root,
         ffmpeg: ffmpeg,
         ffprobe: ffprobe,
         timeout: timeout,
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

  defp executable_option(opts, name, default) do
    case Keyword.get(opts, name, System.find_executable(default)) do
      executable when is_binary(executable) -> {:ok, executable}
      _missing -> {:error, :executable_not_found}
    end
  end

  defp positive_integer(options, name, default) do
    case Keyword.get(options, name, default) do
      value when is_integer(value) and value > 0 -> {:ok, value}
      _invalid -> {:error, :invalid_limit}
    end
  end

  defp storage_options(settings) do
    Keyword.put(settings.storage_opts, :root, settings.root)
  end
end
