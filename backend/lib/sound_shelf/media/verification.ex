defmodule SoundShelf.Media.Verification do
  @moduledoc """
  Internal strict media verification machinery for the media namespace.

  This module owns the shared decode-and-measure gate typed against the
  source contract, the trusted pre-verification callback point, the
  duration, loudness and true-peak checks and published-master verification.
  The contracts themselves live in `SoundShelf.Media.Verification.SourceContract`
  and `SoundShelf.Media.Verification.PreservationContract`. It is not part
  of the public media facade.
  """

  alias SoundShelf.Audio
  alias SoundShelf.Media
  alias SoundShelf.Media.Artwork
  alias SoundShelf.Media.ChapterShape
  alias SoundShelf.Media.FFmpeg
  alias SoundShelf.Media.Metadata
  alias SoundShelf.Media.Verification.SourceContract
  alias SoundShelf.Storage

  @verified_loudness_tolerance 1.0
  @verified_true_peak_limit -0.95
  @duration_absolute_tolerance 0.25
  @duration_relative_tolerance 0.005
  # Two AAC frames bound the priming/padding discrepancy an AAC candidate may
  # carry compared to the decoded source.
  @aac_frame_samples 2048

  def verify_published_master(reference, supplied, opts \\ []) do
    opts =
      opts
      |> Keyword.put(:measurement_pass, :measure_verification_source)
      |> Keyword.put(:verification_pass, :verify_published)

    with {:ok, metadata} <- Metadata.metadata(supplied),
         {:ok, master_path, master_reference} <-
           resolve_published_master(reference, metadata.title, opts),
         {:ok, contract, _source} <- SourceContract.build(reference, metadata, opts),
         {:ok, observation} <- verify_media(master_path, contract, opts) do
      {:ok,
       %Media.Verified{
         master_reference: master_reference,
         sample_rate: contract.sample_rate,
         channels: contract.channels,
         source_duration: contract.source_duration,
         duration: observation.duration,
         loudness: observation.loudness,
         true_peak: observation.true_peak,
         artwork_warning: Artwork.artwork_warning(contract.expected_artwork)
       }}
    end
  end

  # The shared strict gate, typed against the source contract. A prepared
  # candidate and a published master both pass exactly these checks. The
  # gate reads the encoded media once: the same pass has to decode the whole
  # file and measure the encoded loudness and true peak, so a candidate that
  # only decodes partially never reaches the later checks. The trusted
  # per-call callback runs immediately before that real check.
  def verify_media(path, %SourceContract{} = contract, opts) do
    with :ok <- before_verification(opts),
         {:ok, observation} <- decode_candidate(path, contract.demuxer, opts),
         {:ok, media} <- FFmpeg.probe_candidate(path, opts),
         :ok <- FFmpeg.check_candidate_codec(media, contract),
         :ok <- FFmpeg.check_candidate_layout(media, contract),
         :ok <- check_duration(observation.duration, contract.source_duration, contract),
         :ok <- Metadata.check_tags(media.tags, contract.expected_tags),
         :ok <-
           ChapterShape.check_chapters(
             media.chapters,
             contract.expected_chapters,
             contract.chapter_tolerance
           ),
         :ok <- Artwork.check_artwork(media, path, contract, opts),
         :ok <- check_loudness(observation.loudness),
         :ok <- check_true_peak(observation.true_peak) do
      {:ok, observation}
    end
  end

  # The trusted per-call callback. It is application code supplied by the
  # caller for this call only: never a client value, a job argument or a
  # registered stage.
  def before_verification(opts) do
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
             FFmpeg.verification_arguments(path, demuxer, opts),
             FFmpeg.tracked_runner_options(opts, verification_pass(opts))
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

  defp verification_pass(opts) do
    Keyword.get(opts, :verification_pass, :verify_candidate)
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

  defp check_duration(candidate, source, contract) do
    if candidate > 0 and abs(candidate - source) <= duration_tolerance(contract, source) do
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

  defp duration_tolerance(_contract, source) do
    max(@duration_absolute_tolerance, @duration_relative_tolerance * source)
  end
end
