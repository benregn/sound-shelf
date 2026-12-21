defmodule SoundShelf.Media do
  @moduledoc """
  Prepares a private, normalized and verified candidate from an owned local
  MP3 or AAC/M4A source.

  A published master can be verified again without preparing it a second
  time. `verify_published_master/3` resolves the book's own master, measures
  the retained source again and applies the same strict decode, codec,
  container, layout, title, author, loudness, peak and decoded-duration
  checks. It allocates no candidate and runs no encoder.

  The source is resolved through `SoundShelf.Storage`, probed with the
  approved demuxer, measured with the FFmpeg `loudnorm` filter and encoded
  once into a generated, exclusively created attempt directory. The freshly
  probed codec and container choose the encoder: `libmp3lame -q:a 2` into the
  MP3 muxer for MP3, or the native `aac` encoder at `aac_low` profile into
  the `ipod` muxer for AAC/M4A, requesting 64k for mono and 128k for stereo.
  The measurement pass writes no file: it measures the source and discards
  the audio. The single encode pass applies the measured values, so no lossy
  intermediate exists.

  Normalization targets -16 LUFS integrated loudness. MP3 uses a -2 dBTP
  normalization target; AAC uses a -4.125 dBTP target to leave empirically
  validated headroom for the native lossy encoder's true-peak overshoot. These
  are normalization targets, not acceptance thresholds: both formats keep the
  same encoded-master gate of -16 LUFS ±1 LU and nominal -1 dBTP true peak,
  with a +0.05 dB tolerance (at most -0.95 dBTP).
  `loudnorm` applies its linear mode when every measured value is supplied and
  the linear constraints hold, and reverts to its dynamic mode otherwise. The
  dynamic mode works at 192 kHz, so the encode sets the output sample rate
  explicitly to the source rate and keeps the source channel layout.

  The encoded candidate is verified before it is reported as prepared. One
  strict decode pass over the whole candidate also measures the encoded
  loudness and true peak. The candidate must keep the source's codec,
  container, sample rate and channel count, decode completely, measure
  within one LU of -16 LUFS, keep its encoded true peak at or below -0.95 dBTP,
  decode to a plausible duration and carry the expected tags.

  The metadata is an exact contract. The caller supplies the entered `title`
  and `author` and may supply the library's own optional `series` and
  `source_url`. The title becomes the title tag, the author the artist tag,
  the series the album tag and the source URL the comment tag. A source URL
  is metadata only: it is never a fetch target.

  The supported source tags are preserved explicitly: `album`, `comment`,
  `date`, `genre` and `composer`. Each one was proven to survive in both the
  MP3 and the AAC/M4A container, so a tag that does not survive in both is
  not part of the contract. The entered title and author always win, a
  supplied series or source URL wins over the source's album or comment, and
  every other supported source tag is carried over unchanged. The candidate
  verification and the published-master verification compare exactly these
  tags, so a dropped supported tag fails both.

  The supported attached artwork is preserved explicitly as well. The encode
  maps the source's attached picture with an explicit `-map 0:v:0` and copies
  it with `-c:v copy`, so the picture reaches the candidate inside the same
  single audio encode. Only the JPEG and PNG cases are supported: a source
  that carries one attached JPEG or PNG picture keeps it, and the candidate
  has to carry the same picture as well. The comparison covers the presence
  of the picture, its `attached_pic` disposition and the identity of its
  payload, so a candidate that lost or replaced the picture fails with
  `:artwork_mismatch`. The payload is measured with the MD5 muxer, which
  reads the picture without writing a file.

  An attached picture of any other codec is a genuine unsupported case: it is
  not mapped into the candidate, the audio stays usable and verified, and the
  result carries a separate artwork warning. That warning is a technical
  observation only: it is never a silent waiver of the supported picture and
  it never changes the audio result. A later worker persists it through the
  library's own artwork warning action.

  The supported source chapters are preserved explicitly as well. The encode
  maps the source's chapters with an explicit `-map_chapters 0`, and the
  candidate and the published master have to carry the same supported
  chapters: the same count, the same order, the same titles and the same
  times within a concrete tolerance. A chapter is supported when it carries
  a title and describes an ordered, non-negative interval; the same rule
  applies to the source and to the candidate. The MP3 encoder delays the
  audio by 1105 samples and shifts the chapter times with it, so the MP3
  tolerance follows the source's sample rate: 50 milliseconds at 44.1 kHz
  and more at the lower supported rates. The AAC/M4A container kept the
  chapter times unchanged, so it uses the 50 millisecond base tolerance. A
  dropped supported chapter fails both verifications with
  `:chapter_mismatch`. No chapter is derived from the audio and no chapter
  is stored anywhere.

  Durations are compared as decoded audio, not as container durations. An MP3
  container can report the duration its encoder recorded, so a truncated file
  can claim the length of the recording it came from. The decoded candidate
  may differ from the decoded source by at most 0.25 seconds or 0.5 percent
  of the source duration; an AAC candidate may additionally differ by two AAC
  frames of priming and padding.

  Every invocation uses a shell-free argument array, only the local `file`
  protocol, the forced source demuxer and a finite deadline of six hours per
  invocation. The measurement and the verification map the source's one audio
  stream explicitly, so an attached picture in the source cannot shorten the
  decoded audio they measure. MOV inputs additionally disable external data
  references and absolute-path aliases before the input flag. The measurement,
  the encode and the verification each get their own deadline, so the
  preparation budget is the sum of the three, not a six-hour total. The source
  sample rate and channel layout are kept explicitly; a source the encoder
  cannot represent is rejected instead of being resampled.

  A prepared candidate is still private. It is not a published master, and
  verification describes the supplied recording only: it is no proof that the
  source contains an entire book.

  Both operations accept one trusted per-call `before_verification` callback.
  It runs immediately before the real verification, so trusted worker code can
  record its own activity at that exact moment. A failing callback stops the
  verification, cleans the failed candidate and keeps the input. The callback
  is application code supplied per call; it is never a client value, a job
  argument or a registered stage.
  """

  alias SoundShelf.Audio
  alias SoundShelf.Media.Artwork
  alias SoundShelf.Media.FFmpeg
  alias SoundShelf.Media.Metadata
  alias SoundShelf.Storage
  alias SoundShelf.Storage.CandidateAttempt

  require Logger

  @verified_loudness_tolerance 1.0
  @verified_true_peak_limit -0.95
  @duration_absolute_tolerance 0.25
  @duration_relative_tolerance 0.005
  # The chapter times are compared with a concrete tolerance. The MP3
  # encoder delays the audio by 1105 samples and shifts the chapter times
  # with it, so the MP3 tolerance follows the source's sample rate. The
  # AAC/M4A container kept the chapter times unchanged.
  @chapter_time_tolerance 0.05
  # The stream-copy remux writes chapters into the millisecond container
  # timebase the generated fixtures proved, so the chapter write compares
  # within one millisecond instead of the encoder-delay tolerance.
  @chapter_write_tolerance 0.001
  @mp3_encoder_delay_samples 1105
  @chapter_rounding_margin 0.005
  @max_label_length 512
  # Two AAC frames bound the priming/padding discrepancy an AAC candidate may
  # carry compared to the decoded source.
  @aac_frame_samples 2048

  defmodule Prepared do
    @moduledoc """
    A private MP3 or AAC/M4A candidate that passed every preparation check.

    The observations are bounded numbers measured from the supplied recording.
    The candidate is not published, not a master, and not proof that the
    source contains an entire book.
    """

    @type t :: %__MODULE__{
            candidate_reference: String.t(),
            sample_rate: pos_integer(),
            channels: pos_integer(),
            source_duration: float(),
            duration: float(),
            loudness: float(),
            true_peak: float(),
            source_loudness: float(),
            normalization_type: atom() | nil,
            artwork_warning: String.t() | nil
          }

    defstruct candidate_reference: nil,
              sample_rate: nil,
              channels: nil,
              source_duration: nil,
              duration: nil,
              loudness: nil,
              true_peak: nil,
              source_loudness: nil,
              normalization_type: nil,
              artwork_warning: nil
  end

  defmodule Verified do
    @moduledoc """
    Safe observations from a published master that passed the shared
    verification.

    The master reference is the owned relative path. The observations are
    bounded numbers measured from the master and from the retained source.
    """

    @type t :: %__MODULE__{
            master_reference: String.t(),
            sample_rate: pos_integer(),
            channels: pos_integer(),
            source_duration: float(),
            duration: float(),
            loudness: float(),
            true_peak: float(),
            artwork_warning: String.t() | nil
          }

    defstruct master_reference: nil,
              sample_rate: nil,
              channels: nil,
              source_duration: nil,
              duration: nil,
              loudness: nil,
              true_peak: nil,
              artwork_warning: nil
  end

  # The attempt context stays private. It carries the absolute candidate path
  # and the storage candidate attempt, and never leaves this module.
  defmodule Attempt do
    @moduledoc """
    Internal preparation context carrying an owned storage candidate and verification expectations.

    This context stays within `SoundShelf.Media`; callers receive a verified candidate instead.
    """

    @type t :: %__MODULE__{
            attempt: CandidateAttempt.t(),
            expected_tags: [{String.t(), String.t()}],
            expected_chapters: [map()],
            expected_artwork: map(),
            codec: String.t(),
            demuxer: String.t(),
            sample_rate: pos_integer(),
            channels: pos_integer(),
            source_duration: float(),
            source_loudness: float(),
            normalization_type: atom() | nil
          }

    defstruct attempt: nil,
              expected_tags: [],
              expected_chapters: [],
              expected_artwork: nil,
              codec: nil,
              demuxer: nil,
              sample_rate: nil,
              channels: nil,
              source_duration: nil,
              source_loudness: nil,
              normalization_type: nil
  end

  # Prepares and verifies an owned candidate from a local source reference.
  # `metadata` carries the entered `title` and `author`, which become the
  # candidate's title and artist tags, and may carry the library's own
  # optional `series` and `source_url`, which become the album and comment
  # tags. The remaining options are trusted
  # application settings: the storage `root`, the FFmpeg `executable`, the
  # `probe` options and the per-invocation `timeout`, `output_limit` and
  # `diagnostic_limit`.
  #
  # Success is returned only after the encoded candidate passed every
  # verification check. The result is a private candidate, not a published
  # master.
  @doc """
  Prepares and verifies an owned MP3 or AAC/M4A candidate from a local
  source reference.

  The source's freshly validated probe chooses the codec: MP3 sources encode
  with `libmp3lame -q:a 2`, AAC/M4A sources with the native `aac` encoder at
  `aac_low` profile into the `ipod` muxer, requesting 64k for mono and 128k
  for stereo. The candidate is encoded once and then verified: it must keep
  the source's codec, container, sample rate and channel count, decode
  completely, measure within one LU of -16 LUFS, keep its encoded true peak
  at or below -0.95 dBTP (nominal -1 dBTP plus 0.05 dB tolerance), decode to a plausible duration and carry the expected
  tags.

  The expected tags are the entered title and author, the supplied optional
  series and source URL and the supported source tags the candidate
  preserves. A dropped supported source tag fails the verification.

  The supported source chapters are preserved as well. The encode maps the
  source's chapters explicitly, and the candidate has to carry the same
  supported chapters: the same count, the same order, the same titles and
  the same times within the concrete tolerance of the source's codec and
  sample rate. A dropped supported chapter fails the verification with
  `:chapter_mismatch`.

  The supported attached picture is preserved as well. The encode maps it
  explicitly with `-map 0:v:0` and copies it with `-c:v copy`, so the
  picture reaches the candidate inside the same single audio encode. The
  candidate has to carry the same picture: the same presence, the same
  `attached_pic` disposition and the same payload. A dropped or replaced
  picture fails the verification with `:artwork_mismatch`. An attached
  picture of another codec is unsupported: it is not copied, the audio stays
  usable and the result carries a separate artwork warning.

  The returned reference is the owned relative candidate reference. The
  absolute attempt path, raw diagnostics and any attempt detail stay private.

  The trusted per-call `before_verification` callback runs immediately before
  the real verification. It returns `:ok` or `{:error, reason}`. A failing
  callback stops the verification, removes the candidate and keeps the
  source.
  """
  @spec prepare_source(Storage.Source.t(), map(), keyword()) ::
          {:ok, Prepared.t()} | {:error, atom()}
  def prepare_source(reference, metadata, opts \\ []) do
    with {:ok, attempt} <- prepare(reference, metadata, opts) do
      case verify(attempt, opts) do
        {:ok, observation} ->
          {:ok, prepared(attempt, observation)}

        {:error, reason} ->
          discard(attempt.attempt, opts)
          {:error, reason}
      end
    end
  end

  @doc """
  Replaces candidate artwork using a bounded local stream-copy remux.

  The existing candidate has already passed the full audio verification. The
  remux copies its audio packets and replaces only the attached picture, then
  the resulting candidate passes the same full verification before it can be
  published. A failed remux leaves the original candidate untouched.
  """
  @spec embed_cover(Storage.Source.t(), Prepared.t(), String.t(), keyword()) ::
          {:ok, Prepared.t()} | {:error, atom()}
  def embed_cover(reference, %Prepared{} = prepared, cover_path, opts \\ []) do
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
           verification_context(
             format,
             prepared.duration,
             candidate_media.tags,
             supported_chapters(candidate_media.chapters),
             cover_art
           ),
         {:ok, _observations} <- verify_media(temporary, context, opts) do
      :ok
    end
  end

  @doc """
  Writes chapter metadata into the book's published master without re-encoding.

  The reference is the book's owned master reference. `chapters` is a
  nonempty list of `%{start: seconds, title: label}` marks in playback order:
  starts are non-negative, finite, strictly increasing at least one
  millisecond apart and inside the master's duration, and labels are
  nonempty bounded text without control characters. Each chapter ends where
  the next one starts; the last ends at the master's container duration.

  The operation remuxes the master with `-c copy`, so the compressed audio,
  the supported tags and the attached artwork are copied, never re-encoded.
  The remuxed candidate is verified against the current master before
  anything is replaced: the compressed audio stream hash must be identical,
  the supported tags and the artwork must match, and the probed chapters
  must carry exactly the requested ordered times and labels within one
  millisecond — the container timebase the generated fixtures proved. A
  failed verification leaves the master byte-identical.

  A master that already carries embedded chapters is refused with
  `:chapters_exist` before anything is written: the chapter helper exists
  for chapterless books, and rewriting would silently replace them.

  AAC/M4A muxers write the first chapter at 0:00 no matter which start the
  metadata carries, so an AAC/M4A caller passes its format-specific starts
  with chapter 1 at 0.0 — anything else is refused with
  `:first_chapter_not_at_zero` before the remux is even attempted. MP3
  preserves a nonzero first start.

  The replacement itself is `SoundShelf.Storage.replace_master/3`: the
  original is kept as a private backup inside the book's `.pre-chapters`
  directory and the master path is never missing. The result carries the
  backup's owned relative path under `:backup_path`.
  """
  @spec write_chapters(Storage.Master.t(), [map()], keyword()) ::
          {:ok, map()} | {:error, atom()}
  def write_chapters(reference, chapters, opts \\ []) do
    with {:ok, master_path} <- Storage.resolve_master(reference, FFmpeg.storage_options(opts)),
         {:ok, media} <- Audio.probe(master_path, FFmpeg.probe_options(opts)),
         {:ok, format} <- FFmpeg.supported_format(media),
         :ok <- check_no_embedded_chapters(media),
         {:ok, plan} <- chapter_plan(chapters, media.duration),
         :ok <- check_first_chapter_start(format, plan) do
      Storage.replace_master(
        reference,
        &remux_chapters(master_path, &1, media, format, plan, opts),
        FFmpeg.storage_options(opts)
      )
    end
  end

  @doc """
  Restores the verified pre-chapters original of a book's published master.

  The reference is the book's owned master reference. The backup is chosen
  and consumed by `SoundShelf.Storage.restore_master_backup/3`; this media
  operation supplies the verification that decides whether that backup really
  is the original media the chapter write preserved. The backup must probe as
  the same supported codec, container, sample rate and channel layout as the
  current master, carry no embedded chapters, keep the compressed audio
  stream byte-identical and preserve the same supported tags and attached
  artwork. A failed verification leaves the chaptered master untouched.

  No remux or copy is needed: the backup already is the original file. The
  storage operation protects it with a fresh hard-link claim for the live
  attempt. Once verified, that claim is atomically renamed over the master
  path, so the master path is never missing. The result carries the consumed
  backup's owned relative path under `:restored_backup_path`.
  """
  @spec restore_original_master(Storage.Master.t(), keyword()) ::
          {:ok, map()} | {:error, atom()}
  def restore_original_master(reference, opts \\ []) do
    with {:ok, master_path} <- Storage.resolve_master(reference, FFmpeg.storage_options(opts)),
         {:ok, master_media} <- Audio.probe(master_path, FFmpeg.probe_options(opts)),
         {:ok, format} <- FFmpeg.supported_format(master_media) do
      Storage.restore_master_backup(
        reference,
        &verify_original_backup(&1, master_path, master_media, format, opts),
        FFmpeg.storage_options(opts)
      )
    end
  end

  # The backup must be the original media the chapter write preserved: the
  # same supported format and layout, no chapters, byte-identical compressed
  # audio and the same supported tags and artwork. These are the write's own
  # comparisons, with the backup as the candidate and chapter absence as the
  # restored shape.
  defp verify_original_backup(backup_path, master_path, master_media, format, opts) do
    with {:ok, media} <- FFmpeg.probe_candidate(backup_path, opts),
         :ok <- FFmpeg.check_candidate_codec(media, format),
         :ok <- FFmpeg.check_candidate_layout(media, format),
         :ok <- check_no_embedded_chapters(media),
         :ok <- check_identical_audio(master_path, backup_path, format.demuxer, opts),
         :ok <- Metadata.check_remuxed_tags(media.tags, master_media.tags) do
      Artwork.check_remuxed_artwork(
        media,
        master_path,
        backup_path,
        master_media,
        format.demuxer,
        opts
      )
    end
  end

  @doc """
  Compares the master's embedded chapters against a write the caller intends.

  The chapters are the same write-shaped list `write_chapters/3` accepts —
  starts in seconds, format-adjusted by the caller — and the comparison is
  the write's own verification: the same plan against the probed duration,
  the same one-millisecond tolerance. The answer is one of three states:

  - `:absent` — the master carries no chapters, so the write is still owed;
  - `:match` — the master's chapters are the intended write, so an
    interrupted attempt has nothing left to do;
  - `:mismatch` — the master carries other chapters, so the intended write
    must not be attempted: rewriting would silently replace them.

  The job layer asks this question on every attempt, so a retry after an
  interruption past the replacement finishes without rewriting and a book
  that drifted away from its draft is refused instead of clobbered.
  """
  @spec chapters_state(Storage.Master.t(), [map()], keyword()) ::
          {:ok, :absent | :match | :mismatch} | {:error, atom()}
  def chapters_state(reference, chapters, opts \\ []) do
    with {:ok, master_path} <- Storage.resolve_master(reference, FFmpeg.storage_options(opts)),
         {:ok, media} <- Audio.probe(master_path, FFmpeg.probe_options(opts)),
         {:ok, plan} <- chapter_plan(chapters, media.duration) do
      {:ok, state_of(media.chapters, plan)}
    end
  end

  defp state_of(chapters, _plan) when chapters in [[], nil], do: :absent

  defp state_of(chapters, plan) do
    case check_remuxed_chapters(chapters, plan) do
      :ok -> :match
      {:error, _reason} -> :mismatch
    end
  end

  # The chapter helper exists for chapterless books: a master that already
  # carries embedded chapters is never rewritten by this operation, because
  # the write would silently replace them. The job layer probes the file
  # itself for its retry decision; this guard keeps the mutating operation
  # honest no matter which caller reaches it.
  defp check_no_embedded_chapters(%{chapters: []}), do: :ok
  defp check_no_embedded_chapters(_media), do: {:error, :chapters_exist}

  # The AAC/M4A muxer writes the first chapter at zero no matter which start
  # the metadata carries, so a nonzero first start can never verify. It is
  # refused before the remux with its own reason instead of spending the
  # remux to discover the same fact as a generic chapter mismatch.
  defp check_first_chapter_start(%{codec: "aac"}, [%{start_ms: start_ms} | _rest])
       when start_ms != 0,
       do: {:error, :first_chapter_not_at_zero}

  defp check_first_chapter_start(_format, _plan), do: :ok

  @doc """
  Verifies an already published master against the retained owned source.

  The reference is the same owned source reference the preparation uses. The
  book's deterministic master path comes from its immutable title and the
  source codec, so this operation verifies exactly the file the publication
  step created. The master is resolved through `Storage.resolve_master/2`,
  which refuses a missing, foreign or symlinked master.

  The retained source is probed and measured again, so the decoded duration
  and the audio layout come from the source that is still on disk. The master
  then passes the same strict checks the prepared candidate passes: a
  complete decode, the source's codec and container, the source's sample rate
  and channel count, the expected tags, the normalized loudness and true
  peak, and the decoded duration.

  The expected tags are the entered title and author, the supplied optional
  series and source URL and the supported source tags, exactly as the
  preparation builds them. A master that dropped a supported source tag
  fails here too, so a rerun cannot accept a master the preparation would
  have refused. The supported source chapters are compared the same way: a
  master that dropped a supported chapter fails with `:chapter_mismatch`. The
  supported attached picture is compared the same way: a master that dropped
  the supported picture fails with `:artwork_mismatch`. A source with an
  unsupported picture produces the same separate artwork warning as the
  preparation, and the audio stays verified.

  The operation allocates no candidate and runs no encoder. It changes nothing
  on disk and returns safe observations or a safe reason.

  The trusted per-call `before_verification` callback runs immediately before
  the real check, exactly as it does for the preparation.
  """
  @spec verify_published_master(Storage.Source.t(), map(), keyword()) ::
          {:ok, Verified.t()} | {:error, atom()}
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
               supported_chapters(media.chapters),
               artwork
             ),
             opts
           ) do
      {:ok,
       %Verified{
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

  # The chapter-write plan validates the caller's marks once and derives the
  # millisecond container times both the metadata file and the verification
  # compare against.
  defp chapter_plan(chapters, duration) when is_list(chapters) do
    with {:ok, marks} <- normalize_marks(chapters),
         :ok <- ordered_marks(marks),
         :ok <- marks_within_duration(marks, duration) do
      {:ok, build_chapter_plan(marks, duration)}
    end
  end

  defp chapter_plan(_chapters, _duration), do: {:error, :invalid_chapters}

  defp normalize_marks([]), do: {:error, :invalid_chapters}

  defp normalize_marks(chapters) do
    marks =
      Enum.reduce_while(chapters, [], fn
        %{start: start, title: title}, acc when is_number(start) and is_binary(title) ->
          trimmed = String.trim(title)

          if start >= 0 and trimmed != "" and String.length(trimmed) <= @max_label_length and
               not Regex.match?(~r/[\x00-\x1F\x7F]/u, trimmed) do
            {:cont, [%{start: start * 1.0, title: trimmed} | acc]}
          else
            {:halt, :error}
          end

        _invalid_mark, _acc ->
          {:halt, :error}
      end)

    case marks do
      :error -> {:error, :invalid_chapters}
      marks -> {:ok, Enum.reverse(marks)}
    end
  end

  # The starts are strictly increasing in seconds and stay strictly
  # increasing after the millisecond rounding, so no chapter collapses into
  # its neighbor.
  defp ordered_marks(marks) do
    starts = Enum.map(marks, & &1.start)
    rounded = Enum.map(starts, &round(&1 * 1000))

    if strictly_increasing?(starts) and strictly_increasing?(rounded) do
      :ok
    else
      {:error, :invalid_chapters}
    end
  end

  defp strictly_increasing?([first, second | rest]),
    do: first < second and strictly_increasing?([second | rest])

  defp strictly_increasing?(_single_or_empty), do: true

  # Every chapter ends inside the audio: the final start is strictly inside
  # the container duration even after the millisecond rounding.
  defp marks_within_duration(marks, duration) do
    last = List.last(marks)

    if last.start < duration and round(last.start * 1000) < round(duration * 1000) do
      :ok
    else
      {:error, :invalid_chapters}
    end
  end

  defp build_chapter_plan(marks, duration) do
    starts = Enum.map(marks, &round(&1.start * 1000))
    ends = tl(starts) ++ [round(duration * 1000)]

    marks
    |> Enum.zip(starts)
    |> Enum.zip(ends)
    |> Enum.map(fn {{mark, start_ms}, end_ms} ->
      %{start_ms: start_ms, end_ms: end_ms, title: mark.title}
    end)
  end

  # The metadata file is a sibling of the temporary inside the reserved
  # directory, so it is private exactly like the temporary. Its removal is
  # an `after` for the same reason the temporary's is.
  defp remux_chapters(master_path, temporary, media, format, plan, opts) do
    metadata_path = temporary <> ".ffmeta"

    try do
      with :ok <- write_ffmetadata(metadata_path, plan),
           :ok <- remux_master(master_path, temporary, metadata_path, media, format, opts) do
        verify_chaptered(master_path, temporary, media, format, plan, opts)
      end
    after
      File.rm(metadata_path)
    end
  end

  defp write_ffmetadata(metadata_path, plan) do
    case File.write(metadata_path, ffmetadata_content(plan)) do
      :ok -> :ok
      {:error, _reason} -> {:error, :chapter_remux_failed}
    end
  end

  defp ffmetadata_content(plan) do
    chapters =
      Enum.map_join(plan, fn chapter ->
        "[CHAPTER]\n" <>
          "TIMEBASE=1/1000\n" <>
          "START=#{chapter.start_ms}\n" <>
          "END=#{chapter.end_ms}\n" <>
          "title=#{escape_ffmetadata(chapter.title)}\n"
      end)

    ";FFMETADATA1\n" <> chapters
  end

  # Keys and values in the FFmetadata format escape the structural
  # characters; control characters are refused by the validation instead.
  defp escape_ffmetadata(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("=", "\\=")
    |> String.replace(";", "\\;")
    |> String.replace("#", "\\#")
  end

  # The remux copies the audio packets and the supported attached picture
  # unchanged and takes the chapters from the metadata input only. The
  # video mapping is conditional: a master without artwork has no video
  # stream to map.
  defp remux_master(master_path, temporary, metadata_path, media, format, opts) do
    arguments =
      ["-hide_banner", "-nostdin", "-v", "error", "-n"] ++
        FFmpeg.input_arguments(format.demuxer, master_path) ++
        ["-protocol_whitelist", "file", "-f", "ffmetadata", "-i", metadata_path] ++
        ["-map", "0:a:0"] ++
        remux_artwork_arguments(media) ++
        [
          "-map_metadata",
          "0",
          "-map_chapters",
          "1",
          "-c",
          "copy",
          "-f",
          FFmpeg.output_muxer(format.codec),
          temporary
        ]

    with {:ok, executable} <- FFmpeg.executable(opts),
         {:ok, _output} <- Audio.run(executable, arguments, FFmpeg.runner_options(opts)),
         {:ok, %File.Stat{type: :regular}} <- File.lstat(temporary) do
      :ok
    else
      {:error, reason} -> {:error, reason}
      _unexpected -> {:error, :chapter_remux_failed}
    end
  end

  defp remux_artwork_arguments(%{artwork: [_single]}),
    do: ["-map", "0:v:0", "-disposition:v:0", "attached_pic"]

  defp remux_artwork_arguments(_media), do: []

  # The candidate is verified against the current master before anything is
  # replaced: identical compressed audio, the same supported tags and
  # artwork, and exactly the requested ordered chapter times and labels
  # within the one-millisecond container timebase.
  defp verify_chaptered(master_path, temporary, master_media, format, plan, opts) do
    with {:ok, media} <- FFmpeg.probe_candidate(temporary, opts),
         :ok <- FFmpeg.check_candidate_codec(media, format),
         :ok <- FFmpeg.check_candidate_layout(media, format),
         :ok <- check_identical_audio(master_path, temporary, format.demuxer, opts),
         :ok <- Metadata.check_remuxed_tags(media.tags, master_media.tags),
         :ok <-
           Artwork.check_remuxed_artwork(
             media,
             master_path,
             temporary,
             master_media,
             format.demuxer,
             opts
           ) do
      check_remuxed_chapters(media.chapters, plan)
    end
  end

  # The compressed audio stream is hashed without decoding, so identical
  # hashes prove the copy kept the audio bytes exactly.
  defp check_identical_audio(master_path, temporary, demuxer, opts) do
    with {:ok, master_hash} <- audio_stream_hash(master_path, demuxer, opts),
         {:ok, candidate_hash} <- audio_stream_hash(temporary, demuxer, opts) do
      if master_hash == candidate_hash do
        :ok
      else
        {:error, :audio_mismatch}
      end
    end
  end

  defp audio_stream_hash(path, demuxer, opts) do
    arguments =
      ["-hide_banner", "-nostdin", "-v", "error"] ++
        FFmpeg.input_arguments(demuxer, path) ++
        ["-map", "0:a:0", "-c", "copy", "-f", "streamhash", "-hash", "sha256", "-"]

    with {:ok, executable} <- FFmpeg.executable(opts),
         {:ok, output} <- Audio.run(executable, arguments, FFmpeg.runner_options(opts)) do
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

  defp check_remuxed_chapters(candidate_chapters, plan) do
    expected =
      Enum.map(plan, fn chapter ->
        %{start: chapter.start_ms / 1000, end: chapter.end_ms / 1000, title: chapter.title}
      end)

    actual = Enum.flat_map(candidate_chapters, &chapter/1)

    if chapter_match?(actual, expected, @chapter_write_tolerance) do
      :ok
    else
      {:error, :chapter_mismatch}
    end
  end

  defp encode_candidate(reference, source, format, measurement, metadata, media, artwork, opts) do
    expected_tags = Metadata.expected_tags(media.tags, metadata)
    expected_chapters = supported_chapters(media.chapters)

    with {:ok, attempt} <-
           Storage.allocate_candidate_attempt(reference, FFmpeg.storage_options(opts)) do
      case encode(source, format, measurement, attempt, expected_tags, artwork, opts) do
        {:ok, stats} ->
          {:ok,
           %Attempt{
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

  # Verification reads the encoded candidate once. The same pass has to decode
  # the whole file and measure the encoded loudness and true peak, so a
  # candidate that only decodes partially never reaches the later checks.
  # The trusted per-call callback runs immediately before that real check.
  defp verify(attempt, opts) do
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
  defp verify_media(path, context, opts) do
    with :ok <- before_verification(opts),
         {:ok, observation} <- decode_candidate(path, context.demuxer, opts),
         {:ok, media} <- FFmpeg.probe_candidate(path, opts),
         :ok <- FFmpeg.check_candidate_codec(media, context),
         :ok <- FFmpeg.check_candidate_layout(media, context),
         :ok <- check_duration(observation.duration, context.source_duration, context),
         :ok <- Metadata.check_tags(media.tags, context.expected_tags),
         :ok <-
           check_chapters(media.chapters, context.expected_chapters, context.chapter_tolerance),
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
  defp verification_context(format, source_duration, expected_tags, expected_chapters, artwork) do
    %{
      codec: format.codec,
      demuxer: format.demuxer,
      sample_rate: format.sample_rate,
      channels: format.channels,
      source_duration: source_duration,
      expected_tags: expected_tags,
      expected_chapters: expected_chapters,
      expected_artwork: artwork,
      chapter_tolerance: chapter_tolerance(format)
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

  # The source chapters the candidate has to preserve. A chapter is supported
  # when it carries a title and describes an ordered, non-negative interval.
  # The same rule is applied to the source and to the candidate, so the
  # comparison stays symmetric. The chapter's position relative to the length
  # of the audio is not part of the contract: the container rounds the audio
  # length and the encoder delays the audio, so that boundary cannot be
  # compared reliably.
  defp supported_chapters(chapters) do
    Enum.flat_map(chapters, &chapter/1)
  end

  # One chapter of the probed media, or nothing when it carries no title or
  # describes an implausible interval.
  defp chapter(%{"start_time" => start, "end_time" => stop, "tags" => tags}) do
    with {:ok, start} <- seconds(start),
         {:ok, stop} <- seconds(stop),
         {:ok, title} <- chapter_title(tags),
         true <- start >= 0 and stop >= start do
      [%{start: start, end: stop, title: title}]
    else
      _unsupported -> []
    end
  end

  defp chapter(_chapter), do: []

  defp seconds(value) when is_float(value), do: {:ok, value}

  defp seconds(value) when is_integer(value), do: {:ok, value * 1.0}

  defp seconds(value) when is_binary(value) do
    case Float.parse(value) do
      {number, ""} -> {:ok, number}
      _other -> :error
    end
  end

  defp seconds(_value), do: :error

  defp chapter_title(tags) when is_map(tags) do
    case Map.get(tags, "title") do
      title when is_binary(title) ->
        trimmed = String.trim(title)
        if trimmed == "", do: :error, else: {:ok, trimmed}

      _other ->
        :error
    end
  end

  defp chapter_title(_tags), do: :error

  # The MP3 encoder delay shifts the chapter times of an MP3 candidate by
  # 1105 samples, so that tolerance follows the source's sample rate. The
  # AAC/M4A container kept the chapter times unchanged, so it only needs the
  # base tolerance.
  defp chapter_tolerance(%{codec: "mp3", sample_rate: rate}) do
    max(@chapter_time_tolerance, @mp3_encoder_delay_samples / rate + @chapter_rounding_margin)
  end

  defp chapter_tolerance(_format), do: @chapter_time_tolerance

  # The candidate and the published master have to carry the supported source
  # chapters: the same count, the same order, the same titles and the same
  # times within the concrete tolerance. A dropped supported chapter fails
  # here, before the source may be cleaned up.
  defp check_chapters(chapters, expected_chapters, tolerance) do
    actual = Enum.flat_map(chapters, &chapter/1)

    if chapter_match?(actual, expected_chapters, tolerance) do
      :ok
    else
      {:error, :chapter_mismatch}
    end
  end

  defp chapter_match?(actual, expected, tolerance)
       when length(actual) == length(expected) do
    actual
    |> Enum.zip(expected)
    |> Enum.all?(fn {chapter, expected_chapter} ->
      chapter.title == expected_chapter.title and
        within_tolerance?(chapter.start, expected_chapter.start, tolerance) and
        within_tolerance?(chapter.end, expected_chapter.end, tolerance)
    end)
  end

  defp chapter_match?(_actual, _expected, _tolerance), do: false

  defp within_tolerance?(actual, expected, tolerance) do
    abs(actual - expected) <= tolerance
  end

  defp prepared(attempt, observation) do
    %Prepared{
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
