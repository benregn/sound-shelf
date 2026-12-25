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
  the audio. When loudnorm has to use its dynamic mode, up to three
  null-output calibration passes adjust that mode's offset before encoding.
  Calibration writes no media and is not an encode. The single lossy encode
  pass applies the measured or calibrated values, so no lossy intermediate
  exists.

  Normalization targets -16 LUFS integrated loudness. MP3 uses a -2 dBTP
  normalization target; AAC uses a -4.125 dBTP target to leave empirically
  validated headroom for the native lossy encoder's true-peak overshoot. These
  are normalization targets, not acceptance thresholds: both formats keep the
  same encoded-master gate of -16 LUFS ±1 LU and nominal -1 dBTP true peak,
  with a +0.05 dB tolerance (at most -0.95 dBTP).
  `loudnorm` applies its linear mode when every measured value is supplied and
  the linear constraints hold, and reverts to its dynamic mode otherwise.
  Dynamic loudnorm does not guarantee the integrated target when its true
  peak limiter is active, so the preparation calibrates its offset with the
  exact encode filter chain before the encode. The dynamic mode works at
  192 kHz, so the encode sets the output sample rate explicitly to the source
  rate and keeps the source channel layout.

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

  Both operations also accept one trusted per-call `on_progress` callback of
  arity 3, `(pass, runner_pid, event)`. While it is present, the long-running
  FFmpeg passes — the source measurement, each loudness calibration pass, the
  encode, the candidate verification, the verification-source remeasurement
  and the published-master verification — report their decoded position
  through it: `{:position, microseconds}` while a pass advances and `:clear`
  when the pass stops reporting. The pass is one of `:measure_source`,
  `{:calibrate, n}`, `:encode`, `:verify_candidate`,
  `:measure_verification_source` or `:verify_published`. The observation is
  ephemeral and advisory: it never decides media acceptance, it is never a
  job argument, and an invocation that reports no position — an encode that
  copies attached artwork reports none — simply stays silent. Without the
  callback every invocation keeps exactly its untapped arguments and capture
  behavior.
  """

  alias SoundShelf.Storage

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
  defdelegate prepare_source(reference, metadata, opts \\ []), to: SoundShelf.Media.Preparation

  @doc """
  Replaces candidate artwork using a bounded local stream-copy remux.

  The existing candidate has already passed the full audio verification. The
  remux copies its audio packets and replaces only the attached picture, and
  the remuxed candidate is verified as a faithful copy of the verified
  candidate with the supplied artwork: the compressed audio stream hash must
  be identical, the codec, container, sample rate and channel layout must be
  unchanged, the supported tags must match, the chapters must be copied
  unchanged and the supplied picture must be the attached picture exactly.
  A failed remux leaves the original candidate untouched. The published
  master still passes the full source verification before the book is ready.
  """
  @spec embed_cover(Storage.Source.t(), Prepared.t(), String.t(), keyword()) ::
          {:ok, Prepared.t()} | {:error, atom()}
  defdelegate embed_cover(reference, prepared, cover_path, opts \\ []),
    to: SoundShelf.Media.Preparation

  @doc """
  Derives the write-shaped chapters a set of draft positions carries.

  The positions are milliseconds, sorted into playback order, numbered from
  one and converted to seconds. MP3 preserves the first marked start; AAC/M4A
  writes its first chapter at zero because the muxer cannot carry a nonzero
  first chapter start. The chapter review and the write operation share this
  derivation so the confirmed preview is what lands in the file. This is the
  pure derivation for already typed server-side input; `write_chapters/3`
  owns positions validation.
  """
  @spec chapter_plan([integer()], String.t()) :: [map()]
  defdelegate chapter_plan(positions_ms, codec), to: SoundShelf.Media.Chapters

  @doc """
  Checks whether probed embedded chapters are usable with marked positions.

  This read-only check validates the positions and supported media layout,
  accepts a chapterless file, and requires any embedded chapters to match the
  helper's exact codec-adjusted write plan. It never treats the AAC zero
  adjustment as a delivery position: that adjustment is comparison evidence
  only.
  """
  @spec check_marked_chapters(map(), [integer()]) :: :ok | {:error, atom()}
  defdelegate check_marked_chapters(media, positions_ms), to: SoundShelf.Media.Chapters

  @doc """
  Writes the chapters of a book's draft positions into its published master
  without re-encoding.

  The reference is the book's owned master reference. `positions_ms` is a
  nonempty list of distinct non-negative integer millisecond positions inside
  the master's duration. The operation probes the master once, derives the
  codec-adjusted `"Chapter N"` write plan itself and answers the file's own
  truth before it writes:

  - `%{outcome: :already_written}` — the embedded chapters already are that
    pending write, so an interrupted attempt has nothing left to do;
  - `%{outcome: :chapters_mismatch}` — the master carries other chapters,
    which are never silently replaced;
  - `%{outcome: :written, backup_path: path}` — a chapterless master was
    remuxed and replaced, and the original is the private backup at `path`.

  Empty, malformed, duplicate, negative or out-of-duration positions are
  refused with `{:error, :invalid_chapters}`. The plural
  `:chapters_mismatch` outcome is the pre-write file classification; the
  singular `:chapter_mismatch` error remains the verification failure of a
  produced remux and keeps its retriable meaning.

  Failure of the initial master probe is the explicit tagged error
  `{:error, {:initial_probe, reason}}`: the tag lets the job preserve its
  master-unavailability answer while keeping the concrete probe atom.

  The write remuxes the master with `-c copy`, so the compressed audio, the
  supported tags and the attached artwork are copied, never re-encoded. The
  remuxed candidate is verified against the current master before anything
  is replaced: the compressed audio stream hash must be identical, the
  supported tags and the artwork must match, and the probed chapters must
  carry exactly the derived ordered times and titles within one millisecond.
  A failed verification leaves the master byte-identical.

  AAC/M4A muxers write the first chapter at 0:00 no matter which start the
  metadata carries, so the derivation writes chapter 1 at zero there. MP3
  preserves a nonzero first start. The replacement itself is
  `SoundShelf.Storage.replace_master/3`, so the master path is never
  missing.
  """
  @spec write_chapters(Storage.Master.t(), [integer()], keyword()) ::
          {:ok, map()} | {:error, atom()} | {:error, {:initial_probe, atom()}}
  defdelegate write_chapters(reference, positions_ms, opts \\ []), to: SoundShelf.Media.Chapters

  @doc """
  Restores the verified pre-chapters original of a book's published master.

  The reference is the book's owned master reference. The backup is chosen
  and consumed by `SoundShelf.Storage.restore_master_backup/3`; this media
  operation supplies the verification that decides whether that backup really
  is the original media the chapter write preserved. The backup must probe as
  the same supported codec, container, sample rate and channel layout as the
  current master, carry no embedded chapters, keep the compressed audio
  stream byte-identical and preserve the same supported tags and attached
  artwork. A failed verification leaves the chaptered master untouched. A
  backup that itself carries chapters is refused with `:chapters_exist`;
  that atom now belongs only to this backup corruption, never to chapters
  already present in the master being written.

  The operation probes the master once and answers the file's own truth
  first: a chapterless master is `%{outcome: :already_chapterless}` and no
  backup is consumed. For a chaptered master, no remux or copy is needed:
  the backup already is the original file. The storage operation protects it
  with a fresh hard-link claim for the live attempt. Once verified, that
  claim is atomically renamed over the master path, so the master path is
  never missing. A restored result carries the consumed backup's owned
  relative path under `:restored_backup_path`. Failure of the initial
  master probe uses the same explicit `{:initial_probe, reason}` error tag
  as the write.
  """
  @spec restore_original_master(Storage.Master.t(), keyword()) ::
          {:ok, map()} | {:error, atom()} | {:error, {:initial_probe, atom()}}
  defdelegate restore_original_master(reference, opts \\ []), to: SoundShelf.Media.Chapters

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
  defdelegate verify_published_master(reference, supplied, opts \\ []),
    to: SoundShelf.Media.Verification
end
