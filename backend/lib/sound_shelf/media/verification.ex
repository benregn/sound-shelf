defmodule SoundShelf.Media.Verification do
  @moduledoc """
  Internal strict media verification machinery for the media namespace.

  This module owns the single decode-and-measure gate shared by prepared
  candidates and published masters, the verification context contract, the
  trusted pre-verification callback point, duration/loudness/true-peak checks
  and published-master verification. It is not part of the public media facade.
  """

  alias SoundShelf.Audio
  alias SoundShelf.Media
  alias SoundShelf.Media.Artwork
  alias SoundShelf.Media.Chapters
  alias SoundShelf.Media.FFmpeg
  alias SoundShelf.Media.Metadata
  alias SoundShelf.Storage

  @verified_loudness_tolerance 1.0
  @verified_true_peak_limit -0.95
  @duration_absolute_tolerance 0.25
  @duration_relative_tolerance 0.005
  # Two AAC frames bound the priming/padding discrepancy an AAC candidate may
  # carry compared to the decoded source.
  @aac_frame_samples 2048

  def verify_published_master(reference, supplied, opts \\ []) do
    with {:ok, metadata} <- Metadata.metadata(supplied),
         {:ok, master_path, master_reference} <-
           resolve_published_master(reference, metadata.title, opts),
         {:ok, source} <- FFmpeg.resolve(reference, opts),
         {:ok, media} <- Audio.probe(source, FFmpeg.probe_options(opts)),
         {:ok, format} <- FFmpeg.supported_format(media),
         {:ok, artwork} <- Artwork.expected_artwork(source, media, opts),
         {:ok, measurement} <- FFmpeg.measure(source, format, opts),
         {:ok, observation} <-
           verify_media(
             master_path,
             verification_context(
               format,
               measurement.duration,
               Metadata.expected_tags(media.tags, metadata),
               Chapters.supported_chapters(media.chapters),
               artwork
             ),
             opts
           ) do
      {:ok,
       %Media.Verified{
         master_reference: master_reference,
         sample_rate: format.sample_rate,
         channels: format.channels,
         source_duration: measurement.duration,
         duration: observation.duration,
         loudness: observation.loudness,
         true_peak: observation.true_peak,
         artwork_warning: Artwork.artwork_warning(artwork)
       }}
    end
  end

  # Verification reads the encoded candidate once. The same pass has to decode
  # the whole file and measure the encoded loudness and true peak, so a
  # candidate that only decodes partially never reaches the later checks.
  # The trusted per-call callback runs immediately before that real check.
  def verify(attempt, opts) do
    context =
      verification_context(
        %{
          codec: attempt.codec,
          demuxer: attempt.demuxer,
          sample_rate: attempt.sample_rate,
          channels: attempt.channels
        },
        attempt.source_duration,
        attempt.expected_tags,
        attempt.expected_chapters,
        attempt.expected_artwork
      )

    verify_media(attempt.attempt.candidate_path, context, opts)
  end

  # The shared strict gate. A prepared candidate and a published master both
  # pass exactly these checks.
  def verify_media(path, context, opts) do
    with :ok <- before_verification(opts),
         {:ok, observation} <- decode_candidate(path, context.demuxer, opts),
         {:ok, media} <- FFmpeg.probe_candidate(path, opts),
         :ok <- FFmpeg.check_candidate_codec(media, context),
         :ok <- FFmpeg.check_candidate_layout(media, context),
         :ok <- check_duration(observation.duration, context.source_duration, context),
         :ok <- Metadata.check_tags(media.tags, context.expected_tags),
         :ok <-
           Chapters.check_chapters(
             media.chapters,
             context.expected_chapters,
             context.chapter_tolerance
           ),
         :ok <- Artwork.check_artwork(media, path, context, opts),
         :ok <- check_loudness(observation.loudness),
         :ok <- check_true_peak(observation.true_peak) do
      {:ok, observation}
    end
  end

  # The expected baseline of the verification: the codec, container and audio
  # layout of the source, its freshly measured decoded duration, the tags the
  # candidate has to carry, the supported chapters it has to preserve and the
  # attached picture it has to keep.
  def verification_context(format, source_duration, expected_tags, expected_chapters, artwork) do
    %{
      codec: format.codec,
      demuxer: format.demuxer,
      sample_rate: format.sample_rate,
      channels: format.channels,
      source_duration: source_duration,
      expected_tags: expected_tags,
      expected_chapters: expected_chapters,
      expected_artwork: artwork,
      chapter_tolerance: Chapters.chapter_tolerance(format)
    }
  end

  # The trusted per-call callback. It is application code supplied by the
  # caller for this call only: never a client value, a job argument or a
  # registered stage.
  defp before_verification(opts) do
    case Keyword.get(opts, :before_verification) do
      nil ->
        :ok

      callback when is_function(callback, 0) ->
        invoke_callback(callback)

      _invalid ->
        {:error, :invalid_callback}
    end
  end

  # The contract is a returned outcome: a raised failure is a bug in
  # trusted callback code, and it crashes the attempt so the job retries
  # with the original failure visible instead of a routine refusal.
  defp invoke_callback(callback) do
    case callback.() do
      :ok -> :ok
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _other -> {:error, :verification_callback_failed}
    end
  end

  # The published master is the book's own deterministic file. The absolute
  # path is never taken from the caller. A storage failure is returned as its
  # own safe reason.
  defp resolve_published_master(reference, title, opts) do
    with {:ok, master_reference} <- Storage.expected_master_path(reference, title),
         master = %Storage.Master{
           audiobook_id: reference.audiobook_id,
           storage_directory: reference.storage_directory,
           master_path: master_reference
         },
         {:ok, master_path} <- Storage.resolve_master(master, FFmpeg.storage_options(opts)) do
      {:ok, master_path, master_reference}
    end
  end

  defp decode_candidate(path, demuxer, opts) do
    with {:ok, executable} <- FFmpeg.executable(opts),
         {:ok, output} <-
           Audio.run(
             executable,
             FFmpeg.verification_arguments(path, demuxer),
             FFmpeg.runner_options(opts)
           ),
         true <- FFmpeg.clean_diagnostics?(output.stderr),
         {:ok, stats} <- FFmpeg.parse_stats(output.stdout),
         {:ok, loudness} <- FFmpeg.measured_number(stats, "input_i"),
         {:ok, true_peak} <- FFmpeg.measured_number(stats, "input_tp"),
         {:ok, duration} <- FFmpeg.decoded_duration(output.stderr) do
      {:ok, %{duration: duration, loudness: loudness, true_peak: true_peak}}
    else
      false -> {:error, :decode_failed}
      {:error, :command_failed} -> {:error, :decode_failed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp check_loudness(loudness) do
    if abs(loudness - FFmpeg.target_loudness()) <= @verified_loudness_tolerance do
      :ok
    else
      {:error, :loudness_out_of_range}
    end
  end

  defp check_true_peak(true_peak) do
    if true_peak <= @verified_true_peak_limit do
      :ok
    else
      {:error, :true_peak_too_high}
    end
  end

  defp check_duration(candidate, source, context) do
    if candidate > 0 and abs(candidate - source) <= duration_tolerance(context, source) do
      :ok
    else
      {:error, :duration_mismatch}
    end
  end

  # AAC framing, priming and padding can shift the decoded duration by up to
  # two frames; that allowance only matters at the lowest supported rates and
  # does not grow with the recording.
  defp duration_tolerance(%{codec: "aac", sample_rate: rate}, source) do
    Enum.max([
      @duration_absolute_tolerance,
      @duration_relative_tolerance * source,
      @aac_frame_samples / rate
    ])
  end

  defp duration_tolerance(_attempt, source) do
    max(@duration_absolute_tolerance, @duration_relative_tolerance * source)
  end
end
