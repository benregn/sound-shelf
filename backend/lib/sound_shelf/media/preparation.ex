defmodule SoundShelf.Media.Preparation do
  @moduledoc """
  Internal candidate preparation and cover-embedding machinery for the media
  namespace.

  This module owns the preparation orchestration: source resolution and
  measurement, the single normalization encode, private candidate-attempt
  construction and cleanup, verified-candidate result assembly, and the
  bounded stream-copy cover remux whose result is verified before storage
  replaces the candidate. The preparation attempt context stays inside the
  media namespace; callers receive only the facade's safe prepared result.
  It is not part of the public media facade.
  """

  alias SoundShelf.Audio
  alias SoundShelf.Media
  alias SoundShelf.Media.Artwork
  alias SoundShelf.Media.Chapters
  alias SoundShelf.Media.FFmpeg
  alias SoundShelf.Media.Metadata
  alias SoundShelf.Media.Verification
  alias SoundShelf.Storage
  alias SoundShelf.Storage.CandidateAttempt

  require Logger

  def prepare_source(reference, metadata, opts \\ []) do
    with {:ok, attempt} <- prepare(reference, metadata, opts) do
      case Verification.verify(attempt, opts) do
        {:ok, observation} ->
          {:ok, prepared(attempt, observation)}

        {:error, reason} ->
          discard(attempt.attempt, opts)
          {:error, reason}
      end
    end
  end

  def embed_cover(reference, %Media.Prepared{} = prepared, cover_path, opts \\ []) do
    with {:ok, source} <- FFmpeg.resolve(reference, opts),
         {:ok, source_media} <- Audio.probe(source, FFmpeg.probe_options(opts)),
         {:ok, format} <- FFmpeg.supported_format(source_media),
         {:ok, cover_art} <- Artwork.supplied_artwork(cover_path, opts),
         {:ok, attempt} <- candidate_attempt(reference, prepared),
         :ok <-
           Storage.replace_candidate(
             attempt,
             &remux_verified_cover(&1, &2, prepared, format, cover_art, cover_path, opts),
             FFmpeg.storage_options(opts)
           ) do
      {:ok, %{prepared | artwork_warning: nil}}
    end
  end

  # The produce callback the storage operation invokes inside the protected
  # window: the validated candidate is probed, its audio packets are copied
  # into the remuxed temporary with only the attached picture replaced, and
  # the temporary passes the same full verification before storage may
  # rename it over the candidate.
  defp remux_verified_cover(candidate, temporary, prepared, format, cover_art, cover_path, opts) do
    with {:ok, candidate_media} <- FFmpeg.probe_candidate(candidate, opts),
         :ok <- remux_cover(candidate, temporary, format, cover_path, opts),
         context =
           Verification.verification_context(
             format,
             prepared.duration,
             candidate_media.tags,
             Chapters.supported_chapters(candidate_media.chapters),
             cover_art
           ),
         {:ok, _observations} <- Verification.verify_media(temporary, context, opts) do
      :ok
    end
  end

  # The shared orchestration. It resolves, probes, measures and encodes once,
  # and keeps the attempt context private for the verification step.
  defp prepare(reference, supplied, opts) do
    with {:ok, metadata} <- Metadata.metadata(supplied),
         {:ok, source} <- FFmpeg.resolve(reference, opts),
         {:ok, media} <- Audio.probe(source, FFmpeg.probe_options(opts)),
         {:ok, format} <- FFmpeg.supported_format(media),
         {:ok, artwork} <- Artwork.expected_artwork(source, media, opts),
         {:ok, measurement} <- FFmpeg.measure(source, format, opts) do
      encode_candidate(reference, source, format, measurement, metadata, media, artwork, opts)
    end
  end

  defp encode_candidate(reference, source, format, measurement, metadata, media, artwork, opts) do
    expected_tags = Metadata.expected_tags(media.tags, metadata)
    expected_chapters = Chapters.supported_chapters(media.chapters)

    with {:ok, attempt} <-
           Storage.allocate_candidate_attempt(reference, FFmpeg.storage_options(opts)) do
      case encode(source, format, measurement, attempt, expected_tags, artwork, opts) do
        {:ok, stats} ->
          {:ok,
           %SoundShelf.Media.Attempt{
             attempt: attempt,
             expected_tags: expected_tags,
             expected_chapters: expected_chapters,
             expected_artwork: artwork,
             codec: format.codec,
             demuxer: format.demuxer,
             sample_rate: format.sample_rate,
             channels: format.channels,
             source_duration: measurement.duration,
             source_loudness: measurement.values.input_i,
             normalization_type: FFmpeg.normalization_type(stats)
           }}

        {:error, reason} ->
          discard(attempt, opts)
          {:error, reason}
      end
    end
  end

  defp encode(source, format, measurement, attempt, expected_tags, artwork, opts) do
    arguments =
      FFmpeg.encode_arguments(
        source,
        format,
        measurement.values,
        attempt.candidate_path,
        expected_tags,
        artwork
      )

    with {:ok, executable} <- FFmpeg.executable(opts),
         {:ok, output} <- Audio.run(executable, arguments, FFmpeg.runner_options(opts)),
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

  defp prepared(attempt, observation) do
    %Media.Prepared{
      candidate_reference: attempt.attempt.candidate_reference,
      sample_rate: attempt.sample_rate,
      channels: attempt.channels,
      source_duration: attempt.source_duration,
      duration: observation.duration,
      loudness: observation.loudness,
      true_peak: observation.true_peak,
      source_loudness: attempt.source_loudness,
      normalization_type: attempt.normalization_type,
      artwork_warning: Artwork.artwork_warning(attempt.expected_artwork)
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

  defp remux_cover(candidate, temporary, format, cover_path, opts) do
    arguments =
      ["-hide_banner", "-nostdin", "-v", "error", "-n", "-copyts"] ++
        FFmpeg.input_arguments(format.demuxer, candidate) ++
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
          FFmpeg.output_muxer(format.codec),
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
