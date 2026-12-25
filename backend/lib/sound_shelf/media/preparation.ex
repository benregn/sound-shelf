defmodule SoundShelf.Media.Preparation do
  @moduledoc """
  Internal candidate preparation and cover-embedding machinery for the media
  namespace.

  This module owns the preparation orchestration: the source contract
  construction the verification shares, bounded null-output loudness
  calibration for dynamic normalization, the single lossy encode, private
  candidate-attempt construction and cleanup, verified-candidate result
  assembly, and the bounded stream-copy cover remux whose result is
  verified against the preservation contract before storage replaces the
  candidate. The preparation attempt context stays inside the media
  namespace; callers receive only the facade's safe prepared result.
  It is not part of the public media facade.
  """

  alias SoundShelf.Audio
  alias SoundShelf.Media
  alias SoundShelf.Media.Artwork
  alias SoundShelf.Media.FFmpeg
  alias SoundShelf.Media.Metadata
  alias SoundShelf.Media.Verification
  alias SoundShelf.Storage
  alias SoundShelf.Storage.CandidateAttempt

  require Logger

  def prepare_source(reference, metadata, opts \\ []) do
    with {:ok, attempt, contract} <- prepare(reference, metadata, opts) do
      opts = Keyword.put(opts, :verification_pass, :verify_candidate)

      case Verification.verify_media(attempt.attempt.candidate_path, contract, opts) do
        {:ok, observation} ->
          {:ok, prepared(attempt, contract, observation)}

        {:error, reason} ->
          discard(attempt.attempt, opts)
          {:error, reason}
      end
    end
  end

  def embed_cover(reference, %Media.Prepared{} = prepared, cover_path, opts \\ []) do
    with {:ok, cover_art} <- Artwork.supplied_artwork(cover_path, opts),
         {:ok, attempt} <- candidate_attempt(reference, prepared),
         :ok <-
           Storage.replace_candidate(
             attempt,
             &remux_verified_cover(&1, &2, cover_art, cover_path, opts),
             FFmpeg.storage_options(opts)
           ) do
      {:ok, %{prepared | artwork_warning: nil}}
    end
  end

  # The produce callback the storage operation invokes inside the protected
  # window: the validated candidate is probed once, the preservation contract
  # of the remux is built from it with the supplied artwork as the one
  # intended change, the audio packets are copied into the remuxed temporary
  # with only the attached picture replaced, and the temporary is verified
  # as a faithful copy of the verified candidate before storage may rename
  # it over the candidate. The trusted per-call callback runs immediately
  # before that verification, exactly as it does before the source gate.
  defp remux_verified_cover(candidate, temporary, cover_art, cover_path, opts) do
    with {:ok, candidate_media} <- FFmpeg.probe_candidate(candidate, opts),
         {:ok, contract} <-
           Verification.PreservationContract.build(
             candidate,
             candidate_media,
             :preserved,
             {:replace, cover_art},
             opts
           ),
         :ok <- remux_cover(candidate, temporary, contract, cover_path, opts),
         :ok <- Verification.before_verification(opts) do
      Verification.PreservationContract.check(contract, temporary, opts)
    end
  end

  # The shared orchestration. The source contract constructor resolves,
  # probes, measures and assembles the expectations once, and the same
  # contract feeds the encode and the verification.
  defp prepare(reference, supplied, opts) do
    with {:ok, metadata} <- Metadata.metadata(supplied),
         {:ok, contract, source} <- Verification.SourceContract.build(reference, metadata, opts),
         {:ok, measurement} <-
           FFmpeg.calibrate_measurement(source, contract, contract.measurement, opts),
         :ok <- before_encode(opts),
         {:ok, attempt} <- encode_candidate(reference, source, contract, measurement, opts) do
      {:ok, attempt, contract}
    end
  end

  # The trusted per-call observation point after the source contract and
  # optional calibration are complete and before the one lossy encode starts.
  # It is application code supplied for this call only, never input.
  defp before_encode(opts) do
    case Keyword.get(opts, :before_encode) do
      nil ->
        :ok

      callback when is_function(callback, 0) ->
        case callback.() do
          :ok -> :ok
          {:error, reason} when is_atom(reason) -> {:error, reason}
          _other -> {:error, :encode_callback_failed}
        end

      _invalid ->
        {:error, :invalid_callback}
    end
  end

  defp encode_candidate(reference, source, contract, measurement, opts) do
    with {:ok, attempt} <-
           Storage.allocate_candidate_attempt(reference, FFmpeg.storage_options(opts)) do
      case encode(source, contract, measurement, attempt, opts) do
        {:ok, stats} ->
          {:ok,
           %SoundShelf.Media.Attempt{
             attempt: attempt,
             source_loudness: contract.measurement.input_i,
             normalization_type: FFmpeg.normalization_type(stats)
           }}

        {:error, reason} ->
          discard(attempt, opts)
          {:error, reason}
      end
    end
  end

  # The encode consumes the contract's own expectations: the approved format
  # chooses the encoder, the measurement feeds the loudnorm filter, and the
  # expected tags and artwork are the values the verification checks.
  defp encode(source, contract, measurement, attempt, opts) do
    arguments =
      FFmpeg.encode_arguments(
        source,
        contract,
        measurement,
        attempt.candidate_path,
        contract.expected_tags,
        contract.expected_artwork,
        opts
      )

    with {:ok, executable} <- FFmpeg.executable(opts),
         {:ok, output} <-
           Audio.run(executable, arguments, FFmpeg.tracked_runner_options(opts, :encode)),
         true <- candidate_written?(attempt.candidate_path) do
      harden(attempt.candidate_path)
      {:ok, FFmpeg.encode_stats(output.stdout)}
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

  defp prepared(attempt, contract, observation) do
    %Media.Prepared{
      candidate_reference: attempt.attempt.candidate_reference,
      sample_rate: contract.sample_rate,
      channels: contract.channels,
      source_duration: contract.source_duration,
      duration: observation.duration,
      loudness: observation.loudness,
      true_peak: observation.true_peak,
      source_loudness: attempt.source_loudness,
      normalization_type: attempt.normalization_type,
      artwork_warning: Artwork.artwork_warning(contract.expected_artwork)
    }
  end

  defp discard(attempt, opts) do
    case Storage.discard_candidate_attempt(attempt, FFmpeg.storage_options(opts)) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "candidate_cleanup_failed event=candidate_cleanup_failed id=#{attempt.source.audiobook_id} operation=discard reason=#{reason}"
        )

        :ok
    end
  end

  # The attempt descriptor is reconstructed from the values the caller
  # already owns: the validated source reference and the relative candidate
  # reference the preparation returned. Storage strictly revalidates the
  # reconstruction before anything is written.
  defp candidate_attempt(reference, prepared) do
    {:ok,
     %CandidateAttempt{
       source: reference,
       attempt_directory: Path.dirname(prepared.candidate_reference),
       candidate_reference: prepared.candidate_reference
     }}
  end

  defp remux_cover(candidate, temporary, contract, cover_path, opts) do
    arguments =
      ["-hide_banner", "-nostdin", "-v", "error", "-n", "-copyts"] ++
        FFmpeg.input_arguments(contract.demuxer, candidate) ++
        ["-protocol_whitelist", "file", "-f", "image2", "-i", cover_path] ++
        [
          "-map",
          "0:a:0",
          "-map",
          "1:v:0",
          "-map_metadata",
          "0",
          "-map_chapters",
          "0",
          "-c",
          "copy",
          "-disposition:v:0",
          "attached_pic",
          "-f",
          FFmpeg.output_muxer(contract.codec),
          temporary
        ]

    # The produced temporary is validated, hardened and renamed by the
    # storage operation: media only produces the remuxed stream here.
    with {:ok, executable} <- FFmpeg.executable(opts),
         {:ok, _output} <- Audio.run(executable, arguments, FFmpeg.runner_options(opts)) do
      :ok
    else
      {:error, reason} -> {:error, reason}
      _unexpected -> {:error, :cover_embed_failed}
    end
  end
end
