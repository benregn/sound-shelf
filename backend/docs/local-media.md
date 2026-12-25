# Local media

## Reservations and local sources

`SoundShelf.Storage.reserve_audiobook/2` creates a private book directory and a version-2 owner marker before a source or codec exists. It returns only a generated UUIDv7 `audiobook_id` and relative `storage_directory`. Creating a reservation creates no audiobook or job and starts no processing. Author/title labels become sanitized components capped at 180 UTF-8 bytes, allowing space for collision suffixes. Existing reservations are not adopted or overwritten; retries are bounded to 100 names.

A trusted local producer allocates a source attempt, writes one completed recording to its fixed output name without overwriting, and finishes the attempt as MP3 or M4A:

```elixir
alias SoundShelf.Storage

{:ok, reservation} =
  Storage.reserve_audiobook(
    %{author: "A. Writer", title: "Book"},
    root: storage_root
  )

{:ok, attempt} = Storage.allocate_source_attempt(reservation, root: storage_root)
output = Path.join(attempt.absolute_directory, "source.m4a")
# The trusted producer creates `output` exclusively and completes the recording.

{:ok, reference} = Storage.finish_source_attempt(attempt, :m4a, root: storage_root)
{:ok, absolute_source_path} = Storage.resolve_source(reference, root: storage_root)
```

The attempt handle is a `%SoundShelf.Storage.SourceAttempt{}` struct carrying the reserved `audiobook_id` and `storage_directory`, the relative `source_directory`, and an `absolute_directory` for the trusted writer. It is the unfinished allocation only: it is not a source reference, and it is never accepted where a `%SoundShelf.Storage.Source{}` is required. Completion accepts only `:mp3` or `:m4a`, checks the owned regular file, hardens its permissions, probes the actual codec/container pair, and syncs the file and directory. The completed reference is a `%SoundShelf.Storage.Source{}` struct containing only `audiobook_id`, `storage_directory`, and relative `source_path`:

```text
A. Writer/Book/.source-<uuid v7>/source.m4a
```

Resolution accepts only that exact generated-directory/fixed-basename shape and revalidates the owner, ancestry, private directory, and private regular file. Masters, candidates, markers, arbitrary paths, and symlinks are not source references. Absolute writer paths and raw diagnostics do not appear in the completed reference.

### Upload staging

`SoundShelf.Storage.stage_upload/3` uses the same reserve → allocate → finish path for a trusted server-side upload. It validates the submitted filename, streams the input with a byte cap, probes the durable copy, and returns the same `%SoundShelf.Storage.Source{}` source reference. There is no upload HTTP endpoint at this boundary.

```elixir
{:ok, reference} =
  Storage.stage_upload(
    %{path: trusted_upload_path, filename: "book.mp3"},
    %{author: "A. Writer", title: "Book"},
    root: storage_root
  )
```

Submitted filenames supply only a validated `.mp3` or `.m4a` extension, case-insensitively. The copied source survives removal of the original upload and the staging caller's exit. Preparation is a separate explicit step, described in [Verified source preparation](#verified-source-preparation).

### Trusted acceptance

`SoundShelf.Library.accept_upload/2` accepts one staged upload. Only the approved metadata is ordinary input; the identity of the staged reservation is a private argument:

```elixir
{:ok, audiobook} =
  Library.accept_upload(
    %{
      title: "Book",
      author: "A. Writer",
      series: "A Series",
      source_url: "https://example.com/books/book"
    },
    private_arguments: %{staged_source: reference}
  )
```

`reference` is exactly the `%SoundShelf.Storage.Source{}` reference of `Storage.stage_upload/3`: the reserved `audiobook_id`, the reserved `storage_directory` and the relative `source_path`. The action copies them into the record's identity, its directory and its retained source reference. Ordinary input cannot set the identity, the paths, the state, the activity, the master, the errors, the acquisition kind, or the staged reference itself.

A known rejection leaves nothing behind. After its transaction the action removes the known source and then the empty reservation. It never removes the source of a committed audiobook: a record with the same identity keeps it, and a lookup that cannot read the outcome keeps the files too. Only a known rejection is cleaned up. An unknown outcome, such as a database error that cannot say whether the record was written, keeps the staged source and stays uncertain.

- `Ash.Error.Invalid` — a known rejection: nothing was committed. The staged files are gone, unless a committed audiobook owns them or the cleanup was refused and logged. The upload may be corrected and staged again.
- `Ash.Error.Unknown` — the outcome could not be read. The staged files are kept, and the acceptance is never replayed blindly.

A rejection that Ash finds before the transaction, such as a missing or malformed staged reference, never reaches that cleanup. The trusted caller then runs the one cleanup path, and only for a known rejection. After an unknown outcome the caller runs no cleanup at all, so the staged files stay where they are:

```elixir
:ok = AcceptStagedUpload.cleanup_rejected_source(reference)
{:error, :committed} = AcceptStagedUpload.cleanup_rejected_source(reference)
{:error, :uncertain} = AcceptStagedUpload.cleanup_rejected_source(reference)
```

The path returns `:ok` when the staged files are gone, `{:error, :committed}` when a committed audiobook owns the source, `{:error, :uncertain}` when the outcome could not be read, and `{:error, reason}` when the cleanup was refused. A refused cleanup is logged with a generated identity and an allowlisted reason.

Acceptance commits the record and its import job together, and starts no processing itself. The staged source stays on disk until the worker runs the import.

Only trusted application code may supply local paths, executable overrides or test callbacks. Do not pass client-selected technical options to these calls. Storage settings are listed in the [backend README](../README.md#storage-configuration); trusted callers and tests can override `root:` and `max_upload_bytes:` per call. Trusted tests may also inject a directory-sync callback (`sync_directory_fun:`) to exercise a late durability failure.

### HLS acceptance

`SoundShelf.Library.accept_hls/2` accepts one approved HLS import. The approved metadata and the playlist URL are ordinary input; the identity of the reserved import is a private argument:

```elixir
{:ok, audiobook} =
  Library.accept_hls(
    %{
      title: "Book",
      author: "A. Writer",
      series: "A Series",
      source_url: "https://example.com/books/book",
      playlist_url: "https://media.example.com/book/playlist.m3u8"
    },
    private_arguments: %{reservation: reservation}
  )
```

`reservation` is exactly the two-field reference of `Storage.reserve_audiobook/2`: the reserved `audiobook_id` and the reserved `storage_directory`. The action copies them into the record's identity and its directory and it records the HLS acquisition kind. Ordinary input cannot set the identity, the paths, the state, the activity, the master, the errors, the acquisition kind, or the reservation itself. An upload keeps its own acceptance unchanged: an upload has no playlist URL and an HLS import has no staged source.

The playlist URL is checked for its syntax only, with the ordinary-HTTPS rule of the producer's client: an HTTPS URL with a nonempty host, no credentials and either no port or the default port 443. The acceptance requests nothing. The playlist, its key and its segments are acquired later, by the producer, outside every database transaction.

An HLS audiobook has no source when it is accepted: the recording is acquired later. The private `record_hls_source` action stores the acquired source of that audiobook then. It takes the neutral reference of `SoundShelf.HLS.acquire/3` as a private argument and refuses a reference that names another audiobook, another directory or a source outside the audiobook's own directory.

Acceptance commits the record and its import job together, in the same way as an upload. A known rejection leaves nothing behind: after its transaction the action removes the owned and empty reservation. It never removes the reservation of a committed audiobook, and a lookup that cannot read the outcome keeps it. An unknown outcome, such as a database error that cannot say whether the record was written, keeps the reservation and stays uncertain, so the acceptance is never replayed blindly. A rejection that Ash finds before the transaction never reaches that cleanup; the trusted caller then runs the one cleanup path:

```elixir
:ok = AcceptHlsImport.cleanup_rejected_reservation(reservation)
{:error, :committed} = AcceptHlsImport.cleanup_rejected_reservation(reservation)
{:error, :uncertain} = AcceptHlsImport.cleanup_rejected_reservation(reservation)
```

## HLS acquisition

`SoundShelf.HLS.acquire/3` acquires one completed HLS recording into an owned local source. It is a standalone, DB-free producer: it creates no resource, no job and no endpoint, it publishes nothing and it never marks anything ready. Its only durable effect is one owned source file beneath an existing reservation, reached through the same storage path as an upload.

The caller supplies a trusted reservation and the playlist URL, and nothing else. There is no client-selected codec, container, file name, path or technical override; the remaining options are trusted application settings (the storage `root`, the local `ffmpeg` and `ffprobe` executables, the `timeout` of one local invocation and the storage options).

```elixir
alias SoundShelf.HLS
alias SoundShelf.Storage

{:ok, reservation} =
  Storage.reserve_audiobook(
    %{author: "A. Writer", title: "The Long Book"},
    root: storage_root
  )

{:ok, reference} = HLS.acquire(reservation, playlist_url, root: storage_root)
```

The result is the same neutral source reference the upload staging returns: the generated identity, the storage directory and the relative source path. It carries no absolute path.

### The client

`SoundShelf.HLS.Client` is a small client for one completed HLS recording. It fetches the playlist and its key eagerly and then streams the ordered segments lazily, one at a time, while the producer consumes the stream. The playlist is parsed with the locked `HLS` dependency and every request is made with `Req`. There is no custom parser, no custom transport, no custom name resolution and no custom TLS handling.

The client sends no authorization header and no cookie, and it does not attempt to bypass DRM.

### Supported subset

- **Playlist:** a completed media playlist with `EXT-X-ENDLIST` and ordered segment references, optionally with exactly one identity AES-128 key that has an explicit 16-byte IV. At most 10,000 segments are accepted. The observed recording is a version 3 playlist; the version itself is not enforced.
- **Refused instead of ignored:** master and variant playlists, alternate renditions, key rotation, an implicit or malformed IV, other key methods and key formats, initialization maps, byte ranges, discontinuities and live playlists. The refusal reasons are plain atoms that carry no URL, host, key, token or path.
- **Payload:** MPEG-TS with exactly one stream, which has to be an audio stream, MP3 or AAC. The acquired segments are written to one local scratch file, that file is probed for its codec, and the codec decides the output. A recording with no single supported stream is refused. The segments are not probed or decoded individually, and the acquired duration is not compared with the declared duration.
- **Output:** MP3 becomes an MP3 source and AAC becomes AAC in M4A, by a local stream copy. No audio is re-encoded, so no lossy intermediate exists. The container and the codec are facts about the bytes, never a guess from a file name; the finished source is probed again by the storage completion path.

### Fetch policy and finite settings

The fetch policy is ordinary HTTPS URL validation, not an address-level control. A playlist, key or segment URL is accepted when it is an HTTPS URL with a nonempty hostname, no userinfo and either no port or the default port 443. A non-HTTPS scheme, a URL with credentials and a URL with a port other than 443 are refused before a request is made. The client is not tied to a particular source or host, so there is no host allowlist.

The validation is a URL check. The name is resolved and connected to by the ordinary `Req`/`Mint` stack, whose certificate chain and hostname verification apply to every request. The client does not resolve, pin or inspect addresses: it does not refuse a private or mixed DNS answer set, it does not protect against a rebound name, and it does not follow redirects. The earlier generic fetch policy — public-address enforcement, mixed-DNS refusal, rebinding protection and per-connection address pinning — was withdrawn by the operator in favor of this simpler client and is not present.

| Setting | Default limit |
| --- | --- |
| Playlist body | 2 MiB |
| One media segment | 64 MiB |
| Total plain text of one acquisition | 4 GiB |
| AES-128 key | exactly 16 bytes |
| Connect timeout | 15 s |
| Receive timeout | 60 s |
| Whole-request timeout | 120 s |
| Transient retries per request | 2 |
| Local invocation timeout | 6 h |
| Local invocation output / diagnostics | 1 MiB / 262,144 bytes |

The request limits are the client's own values and are not configurable. The local invocation timeout and the storage root are trusted application settings; a timeout that is not a finite positive integer is refused instead of being ignored.

### Cleanup and retry

The one scratch file of the attempt lives inside the owned attempt directory and is created exclusively, so a file that was already there is never adopted, written to or removed. The scratch is removed before the attempt is finished or discarded, so the attempt holds nothing but its source.

A failed acquisition removes the owned scratch and the source it created, keeps the reservation and every sibling attempt, and keeps its primary reason even when the cleanup itself is refused. A refused cleanup is logged with the generated identity and the reason.

Each acquisition performs the recording transfer from the beginning: there is no segment resume, no partial reuse and no checkpoint. A successful acquisition retains its source. At the higher import level, that retained source is reused on retry when the import worker contract says it is; it is not re-acquired merely because preparation or verification failed.

Nothing is published. The producer creates no resource, no job, no candidate, no master and no download, and it does not normalize the audio. The acquired source is an input for the separate preparation step below, and for the later durable track.

### Metadata, chapters and artwork

The producer copies the metadata and the chapters the acquired recording carries and it infers none. That is a copy of what the recording carries, not a guarantee about every recording: the supported MPEG-TS shape of the observed recording carries no chapters, no artwork and no usable tags, so this observed recording transfers none of them. The entered title and author are applied by the separate preparation step.

### Observed result on the authorized recording

The operator-authorized PubHub recording was acquired through the real public-HTTPS path with the ordinary public key, into an isolated private storage root. The run used the production API and the existing storage path; no URL, key, IV, playlist body or source content was logged, stored in the repository or kept afterwards. The recording is not fixed: an earlier run of the same recording saw five segments and 520.935 s, the later run saw 67 segments and 8035.301 s.

| Observation | Value |
| --- | --- |
| Playlist | version 3 media playlist with `EXT-X-ENDLIST`, 67 ordered MPEG-TS segments, 8035.301 s declared, 17,164 bytes |
| Encryption | one identity AES-128 key of 16 bytes with an explicit IV, no `KEYFORMAT` |
| Acquisition | completed; the playlist and the key were fetched eagerly, the 67 segments were streamed in order |
| Acquired source | AAC in MPEG-4/M4A, one audio stream, 8035.300 s, 50,679,150 bytes |
| Duration difference | 0.001 s against the declared duration of the playlist |
| Chapters and artwork | none in the recording, none in the acquired source |
| Metadata | only container tags (brand, encoder) and stream tags; no title, artist or album tags |
| Attempt directory afterwards | only `source.m4a`; the scratch file was removed |

The preparation handoff of an earlier acquisition of this recording was **refused** with `:true_peak_too_high`: the source measures -20.99 LUFS integrated and -2.76 dBTP true peak. That run used the then-current `-2 dBTP` AAC normalization target and `-1 dBTP` verification shorthand; both are superseded settings for AAC, retained here only to explain the historical refusal. The current contract is the `-4.125 dBTP` AAC normalization target, bounded calibration, and encoded gate of at most `-0.95 dBTP` in [SPEC-audiobook-backend.md](../../SPEC-audiobook-backend.md#media-preparation) and the preparation section below. The standalone acquisition is unaffected; no current-calibration retest of this recording is established here.

This is evidence for the standalone acquisition only. It is not a publication, a normalization result, a job, a browser or download path, and it is not proof that the recording contains an entire audiobook.

## Filesystem ownership and failures

Directories are created as `0700`, files as `0600`. Non-sticky ancestors must be application/root-owned and not group/other-writable. Sticky ancestors are accepted only when root-owned. The storage root, book directory, owner marker and source require application ownership and private permissions. Symlinks are refused.

Success requires copy, sync, close and directory-sync checks to pass. Oversized and empty inputs return `:upload_too_large` and `:empty_upload`. A primary copy/validation error survives later close or cleanup failures. A close failure after successful copying cannot return success. A directory-sync failure after a successful copy and probe returns `:sync_failed` and never a staged reference; the primary error survives a refused cleanup. Sync checks depend on the local filesystem; they do not provide a universal power-loss guarantee.

Source and reservation cleanup are separate operations. `Storage.discard_source_attempt/3` accepts only the typed descriptors: a `%SoundShelf.Storage.SourceAttempt{}` handle or a `%SoundShelf.Storage.Source{}` reference, plus its declared format. It removes only that fixed source and the now-empty source directory; it also works for a partial or already-absent source. Unexpected files, other attempts, candidates, and the book marker are preserved. `Storage.discard_reservation/2` is only for a reservation known not to have been accepted and removes only its valid marker and otherwise-empty book directory. It refuses sources, candidates, unexpected contents, and version-1 markers without deleting or adopting them. Failed upload staging first attempts targeted source cleanup and then empty-reservation cleanup, while preserving the primary error. Cleanup logs contain only a generated identity and allowlisted reason, never raw paths or diagnostics.

Name-based filesystem checks have check/use gaps. Hostile same-UID processes and administrators are outside this ownership model.

## Container validation and results

Accepted pairs are MP3 audio in MP3 files and AAC audio in approved MPEG-4/M4A containers. Filename and MIME type alone are insufficient.

Probing first autodetects with `-format_whitelist` restricted to the one approved demuxer, then runs a forced-demuxer probe. The independent check rejects wrappers such as WAV containing MP3 audio. FFmpeg rejects disallowed demuxers before their header parser runs ([source](https://github.com/FFmpeg/FFmpeg/blob/n8.1.1/libavformat/demux.c#L286-L323)). Both invocations permit only file protocols and disable MOV external/absolute references. Codec, MPEG-4 brand, output shape and chapter ordering are checked.

`Audio.Probe.Stream.sample_rate` is a positive integer for audio, or `nil` for streams without a rate. FFprobe's raw audio rate must still be a positive numeric string, coerced once. Raw chapter maps are preserved; reversed intervals are rejected and equal start/end times are allowed. The probe reports the attached pictures separately in `media.artwork`, and a video stream without the `attached_pic` disposition is refused as invalid media.

## Execution limits

The detection pass uses a 1 MiB format-probe limit, a 5,000,000-byte analysis probe and a 5,000,000-microsecond analysis duration. Each invocation defaults to a 30-second deadline, a 1 MiB stdout limit and a 262,144-byte diagnostic limit. The two sequential invocations each have their own budget and possible termination wait; 30 seconds is not a total `Audio.Probe.probe/2` deadline. Failure diagnostics do not escape through the result.

The runner invokes trusted executables with argument arrays, no shell interpolation and null stdin. On timeout, output overflow or caller exit, it signals the managed direct child, waits up to one second after TERM, then up to three seconds after KILL. Missing termination acknowledgement returns a safe runner failure. Linked-owner death cleanup is eventual.

Descendant termination is not guaranteed. In erlexec 2.5.0, leader exit can discard group escalation state, so a TERM-resistant descendant may survive a returned timeout. Do not execute uploaded programs. The runner and media-parser restrictions are not a process-tree or OS sandbox.

The preparation passes use their own deadline per invocation; see [Verified source preparation](#verified-source-preparation).

## Durable import execution and operator recovery

An accepted upload commits its audiobook and ID-only Oban job together. The upload byte cap defaults to 1 GiB (`SOUND_SHELF_MAX_UPLOAD_BYTES`). The `imports` queue has concurrency one and assumes exactly one queue-consuming application node. Oban performs up to three total attempts per job using its ordinary backoff; a deliberate user retry creates a new job. The worker deadline is 20 hours. Lifeline rescue is configured for 24 hours, beyond that deadline, but it is time-based and can duplicate a worker that is still alive. Neither activity nor an `executing` row by itself proves a subprocess has stopped.

The detail page subscribes to the audiobook's ID-only notification before its initial read, then rereads the audiobook and Oban status as backend truth. Processing details also reconcile every two seconds; a failed notification read has at most three bounded recovery reads. Closing the page does not stop the worker. A fresh page reconstructs state from the database and job history.

The upload source remains owned and referenced through failures and automatic/manual retries. Before readiness, a published master is checked against the retained source and approved metadata; a valid master is reused without another encode, while invalid output is never overwritten or adopted. Only after verified readiness does the worker make targeted best-effort source cleanup and clear the reference through its ready-only action. A cleanup or source-clear failure after ready does not fail the audio job. To clear a retained reference later, first use the checked storage operation to prove the exact owned source is absent; never encode again just to clear it.

### Rare hard-crash procedure

1. Pause the `imports` queue and inspect the one audiobook and its matching Oban job. Do not infer a dead worker from a stale activity value, an old page, or the passage of the 24-hour Lifeline interval.
2. Confirm the identified worker and its direct FFmpeg/FFprobe child are no longer running before using standard Oban cancellation/recovery for that exact job. Do not alter job states by hand or sweep jobs.
3. If the audiobook is still stranded in `processing`, use the guarded Ash failure action for that record, then the normal guarded retry action after the old execution is terminal. A retry revalidates/reuses any owned published master before encoding.
4. Never forge `ready`, delete unknown files, or adopt/overwrite an invalid master. Keep the approved identity and retained source. For a post-ready source-clear failure, prove the exact source is absent with checked storage handling before the internal ready-only clear action; do not re-encode.

Use the versioned [Oban 2.24.2 queue configuration](https://hexdocs.pm/oban/2.24.2/Oban.html), [worker timeout](https://hexdocs.pm/oban/2.24.2/Oban.Worker.html), and [Lifeline semantics](https://hexdocs.pm/oban/2.24.2/Oban.Lifeline.html) when operating the queue. Oban's Basic-engine concurrency limit is local to a node, and Lifeline rescue is a time-based transition, not evidence that a worker died.

### U14 real-browser evidence and limits

Chrome DevTools exercised the explicit upload form, automatic Oban pickup with test-mode execution disabled, close/reopen during a positively observed `executing` job, live detail updates, a generated fault followed by the visible guarded retry, ID-only download, and native-browser playback of the finished generated master. The generated AAC/M4A master downloaded as `audio/mp4`, matched the owned published bytes, and passed a full FFmpeg decode. Browser playback advanced and completed with no media error; this is programmatic browser decode/playback evidence, not human listening or subjective audio-quality evidence.

U14 ran with Elixir 1.20.4/OTP 29.0.6, Phoenix 1.8.16, LiveView 1.2.13, Oban 2.24.2, Chrome 156, and FFmpeg/FFprobe 8.1.1. From `backend/`, `MIX_ENV=dev mix compile --warnings-as-errors`, `MIX_ENV=dev mix assets.build`, and `MIX_ENV=test MIX_TEST_PARTITION=_upload_cEWbsB mix ci` all exited 0; CI passed 453 tests in 204.7 seconds, with strict Credo, zero-clone, and architecture checks clean.

The initial operator-authorized representative M4A run reached the real worker but exhausted all three attempts because native AAC encoding overshot the strict true-peak gate; the source remained retained and no master was marked ready. Review R1 reproduced the failure. An actual-copy FFmpeg sweep selected a format-specific `-4.125 dBTP` AAC normalization target; `-4 dBTP` failed the strict peak limit, while `-4.125 dBTP` passed both unchanged output gates. A subsequent visible browser upload created a new job that the normal automatically executing Oban queue completed on attempt one in the isolated test partition. The finished AAC master passed loudness, true-peak, decode, metadata and duration verification; the browser's ID-only download route served identical bytes, and native browser playback decoded and advanced without a media error. The worker cleared the retained source only after the verified master was ready. This is one successful technical run, not human listening or subjective quality evidence; the detailed private record is `scratch/u14-fix-evidence.md`. At the date of that run, remote supplied covers (M3), HLS, and live-library list refresh (L1) were still later gates. That is a historical status only: those paths now have their own implementation/evidence sections and specs, and this upload observation must not be read as proof or disproof of them.

After the AAC headroom fix, the supervisor reran `MIX_TEST_PARTITION=_upload_cEWbsB mix ci` in the approved isolated partition: 454 tests passed and all quality gates exited 0. The generated high-crest regression independently failed with `:true_peak_too_high` under the old AAC target and passed with the corrected target.

The earlier generated-master run's private record and screenshots remain under git-ignored `scratch/u14-browser/`; they contain no source title, artist, chapter text, artwork, or raw media tags. The R1 record and browser screenshots are under `scratch/u14-fix-evidence.md` and `scratch/u14-fix-browser/`; the downloaded masters and temporary storage have been removed after validation.

## Verified source preparation

`SoundShelf.Media.prepare_source/3` turns an owned local MP3 or AAC/M4A source into a private, normalized and verified candidate. Uploaded and non-upload producers use the same reference and preparation path. It resolves the source through `Storage.resolve_source/2`, probes it, measures its loudness, encodes it once and verifies the encoded file. When the loudness measurement forces FFmpeg's dynamic normalization mode, up to three null-output calibration passes adjust the dynamic offset before that encode. Calibration writes no media and is not an encode. Preparation creates no audiobook, no job and no publication, and it never marks anything ready. The source's freshly validated probe chooses the format; a caller cannot select a conversion.

```elixir
alias SoundShelf.Media

{:ok, prepared} =
  Media.prepare_source(
    reference,
    %{title: "The Long Book", author: "A. Writer"},
    root: storage_root
  )

prepared.candidate_reference
#=> "A. Writer/Book/.attempt-<uuid v7>/candidate.mp3"
# or ".../candidate.m4a" for an AAC/M4A source
```

The candidate stays inside the source reservation's directory: the entered title and author only become the candidate's tags, and never move it.

`metadata` carries the entered `title` and `author` and may carry the library's own optional `series` and `source_url`. The entered title and author are required; every supplied value must be non-blank and at most 512 characters. Any other metadata shape is rejected with `:invalid_metadata` instead of being silently ignored. The chapters of the source are not entered metadata: they are preserved from the source itself (see [Preserved chapters](#preserved-chapters)). The attached picture of the source is preserved from the source itself as well (see [Preserved attached artwork](#preserved-attached-artwork)).

### Preserved and supplied metadata

The candidate's tags are an exact contract. The mapping is:

| Supplied value | Candidate tag |
| --- | --- |
| `title` | `title` |
| `author` | `artist` |
| `series` | `album` |
| `source_url` | `comment` |

A source URL is metadata only. It is stored in the comment tag and is never a fetch target.

```elixir
{:ok, prepared} =
  Media.prepare_source(
    reference,
    %{
      title: "The Long Book",
      author: "A. Writer",
      series: "The Long Series",
      source_url: "https://example.invalid/the-long-book"
    },
    root: storage_root
  )
```

The supported source tags are preserved explicitly: `album`, `comment`, `date`, `genre` and `composer`. Each one was proven to survive in both the MP3 and the AAC/M4A container, so a tag that does not survive in both is not part of the contract. The rules are:

- The entered title and author always win over the source's own title and artist.
- A supplied series wins over the source's album, and a supplied source URL wins over the source's comment.
- Every other supported source tag is carried over unchanged.
- A tag neither the source nor the caller supplies is absent from the contract, so the candidate must not carry it either.

The candidate verification and the published-master verification compare exactly these tags. A dropped supported source tag fails both with `:metadata_mismatch`, so a rerun cannot accept a master the preparation would have refused.

Tags outside the supported set are not part of the contract. They are neither promised to survive nor promised to be stripped: FFmpeg copies some of them by default, and their survival differs between the containers. For example, `publisher` survives in MP3 and is dropped in M4A, which is exactly why it is not in the supported set.

Attached artwork is preserved explicitly; see [Preserved attached artwork](#preserved-attached-artwork).

Checked with an isolated test partition: the focused media and probe suite passed 89 tests, the focused media, probe and storage suite passed 140 tests and the full suite 261, with `mix compile --warnings-as-errors`, `mix format --check-formatted`, strict Credo, zero-duplication and architecture checks green. The evidence comes from generated decorated MP3 and M4A fixtures only; no real recording was used.

### Preserved attached artwork

The source's attached picture is preserved explicitly. The encode maps it with `-map 0:v:0` and copies it with `-c:v copy` and `-disposition:v:0 attached_pic`, so the picture reaches the candidate inside the same single audio encode. The audio is never encoded a second time for the picture.

The contract is narrow and proven, not a codec matrix:

- A **supported** attached picture is one JPEG (`mjpeg`) or PNG (`png`) picture with the `attached_pic` disposition. The source has to carry exactly one such picture.
- The candidate and the published master have to carry the same picture: the same presence, the same `attached_pic` disposition, the same codec and the same payload. The payload is measured with the MD5 muxer (`-map 0:v:0 -c copy -f md5`), which reads the picture without writing a file.
- A dropped or replaced picture fails the candidate verification and the published-master verification with `:artwork_mismatch`. The source is kept and the master stays untouched, so a rerun cannot accept a master whose picture the preparation would have refused.
- An **unsupported** attached picture is any other picture codec, or more than one attached picture. Such a picture is not mapped into the candidate. The audio stays usable and verified, and the result carries a separate artwork warning (`Prepared.artwork_warning` and `Verified.artwork_warning`). The warning is a technical observation only: it never changes the audio result, it never stands in for a missing supported picture, and it is persisted later through the library's own artwork warning action, not by the media module.

The measurement and the verification still map the source's one audio stream explicitly (`-map 0:a:0`), so an attached picture cannot shorten the decoded audio they measure.

Observed support, not universal artwork portability:

- The evidence comes from generated decorated MP3 and M4A fixtures with one attached JPEG or PNG picture only. A GIF or a second attached picture is not covered by this evidence: such a picture is reported as a warning, not silently waived. A picture without the `attached_pic` disposition is refused by the probe as invalid media, and a picture in another container is not a supported source at all.
- The picture is copied, never re-encoded, and the payload comparison proves that the copied bytes are the source's bytes.
- No cover file, no cover resource and no remote cover URL exist here. The artwork warning is a processing observation, not a stored image.

Checked with an isolated test partition: the focused media suite passed 116 tests and the full suite 571, with `mix compile --warnings-as-errors`, `mix format --check-formatted`, strict Credo, zero-duplication and architecture checks green. The artwork evidence comes from generated decorated fixtures only; no real recording was used.

### Preserved chapters

The source's chapters are preserved explicitly. The encode maps them with `-map_chapters 0`, so the candidate does not depend on the muxer's default chapter copy, and the same source chapters are the contract for the candidate verification and for the published-master verification.

A chapter is **supported** when it carries a title and describes an ordered, non-negative interval (`start >= 0`, `end >= start`). The same rule is applied to the source and to the candidate, so the comparison stays symmetric. The position of a chapter relative to the length of the audio is deliberately not part of the contract: the container rounds the audio length and the encoder delays the audio, so that boundary cannot be compared reliably.

The candidate and the published master have to carry the same supported chapters:

- the same count,
- the same order,
- the same titles,
- the same start and end times, each within the tolerance of the source's codec and sample rate.

A dropped, added, reordered or renamed supported chapter fails both verifications with `:chapter_mismatch`, so a rerun cannot accept a master whose chapters the preparation would have refused. The source is kept on such a failure.

The tolerance is concrete and measured, not a rounding convenience. The MP3 encoder delays the audio by 1105 samples and the MP3 chapter times shift with it, so the MP3 tolerance follows the source's sample rate: `max(50 ms, 1105 samples / rate + 5 ms)`. The AAC/M4A container kept the chapter times unchanged, so it uses the 50 ms base tolerance.

Measured on generated sources with the same three chapters (`4.000`, `8.000` and `12.000` seconds):

| Source | Candidate chapter times | Observed shift | Tolerance |
| --- | --- | --- | --- |
| MP3 mono, 8,000 Hz | 3.862 / 7.862 / 11.862 s | 138 ms | 143 ms |
| MP3 mono, 22,050 Hz | 3.950 / 7.950 / 11.950 s | 50 ms | 55 ms |
| MP3 mono, 44,100 Hz | 3.975 / 7.975 / 11.975 s | 25 ms | 50 ms |
| MP3 mono, 48,000 Hz | 3.977 / 7.977 / 11.977 s | 23 ms | 50 ms |
| AAC/M4A mono, 8,000 Hz | 4.000 / 8.000 / 12.000 s | 0 ms | 50 ms |
| AAC/M4A mono, 44,100 Hz | 4.000 / 8.000 / 12.000 s | 0 ms | 50 ms |

The observed shift is exactly 1105 samples divided by the sample rate in every MP3 case, which is why the tolerance follows the rate instead of using one fixed number: a fixed 50 ms tolerance would refuse a legitimate 8,000 Hz MP3.

The test suite covers the 8,000 Hz MP3 row and the 44,100 Hz MP3 and M4A rows, using the decorated fixtures. The other rows were measured with the same FFmpeg encode and probe commands on generated sources with the same three chapters and without the attached picture.

Observed support, not universal chapter portability:

- The evidence comes from generated decorated MP3 and M4A fixtures with three ordered chapters only. The test suite covers MP3 at 8,000 Hz and 44,100 Hz and M4A at 44,100 Hz. A source with a different chapter count, with untitled chapters, with chapters that reach beyond the audio, or in another container is not covered by this evidence.
- A chapter without a title is not part of the contract. It is neither required nor refused in the candidate.
- The chapters are copied from the source as they are. No chapter is derived from the audio, no chapter is inferred from segments, and no chapter is stored in the database. There is no chapter table.
- The contract is a preservation contract for these fixtures, not a promise that every chapter of every container survives every encoder.

Checked with an isolated test partition: the focused media and probe suite passed 89 tests and the full suite 261, with `mix compile --warnings-as-errors`, `mix format --check-formatted`, strict Credo, zero-duplication and architecture checks green. The chapter evidence comes from generated decorated MP3 and M4A fixtures only; no real recording was used.

### The before-verification callback

`prepare_source/3` accepts one trusted per-call `before_verification` callback. It runs immediately before the real verification, after the encode, so trusted worker code can record its own activity at that exact moment:

```elixir
{:ok, prepared} =
  Media.prepare_source(
    reference,
    %{title: "The Long Book", author: "A. Writer"},
    root: storage_root,
    # The caller's own trusted function records the verifying activity here.
    before_verification: fn -> :ok end
  )
```

The callback returns `:ok` or `{:error, reason}`. A failing callback stops the verification, removes the candidate and keeps the source, and the preparation returns the callback's safe reason (`:verification_callback_failed` for an unusable result or a raised exception). An option that is not a zero-arity function is refused with `:invalid_callback`.

The callback is application code supplied for one call. It is never a client value, a job argument, a registered stage or a configurable pipeline, and no stage registry exists.

The candidate is encoded into an exclusively created attempt directory beneath the owned reservation, at a fixed candidate name that starts absent and keeps the source's format (`candidate.mp3` or `candidate.m4a`), so the encoder runs with `-n` and overwrites nothing. The result stays private: it is not a published master, and it is no proof that the source contains an entire book.

### Settings and checks

- Loudness target: `-16 LUFS` integrated. MP3 normalization uses a `-2 dBTP` target. AAC normalization uses a `-4.125 dBTP` target to provide empirically validated pre-encode headroom for native AAC true-peak overshoot. These are encoding targets only; encoded output must meet `-16 LU ±1 LU` and the nominal `-1 dBTP` true-peak limit with a +0.05 dB tolerance, for both codecs.
- Encoder: `libmp3lame -q:a 2` into the MP3 muxer for MP3, or FFmpeg's native `aac` encoder with `-profile:a aac_low` into the `ipod` muxer for AAC/M4A, requesting `64k` for mono and `128k` for stereo. The requested bitrate is a target, not the achieved average; at low rates the encoder uses fewer bits without changing the rate or layout. One lossy encode, no lossy intermediate. The measurement pass discards the audio through the `null` muxer and writes no file. Dynamic normalization uses the same null-output calibration: it runs the exact encode filter chain without the lossy encoder, adjusts the loudnorm offset toward `-16 LUFS` within half a LU over at most three passes, and uses the closest result if the bound is reached.
- The source sample rate and channel layout are set explicitly on the encode, and the candidate is probed again to prove they were preserved. Only mono and stereo sources and rates the chosen encoder accepts are prepared; a source the encoder cannot represent is rejected instead of being resampled. Accepted rates are fixed per codec: for MP3 the MPEG rates `libmp3lame` supports (8,000, 11,025, 12,000, 16,000, 22,050, 24,000, 32,000, 44,100 and 48,000 Hz), and for AAC the native encoder's rates (7,350, 8,000, 11,025, 12,000, 16,000, 22,050, 24,000, 32,000, 44,100, 48,000, 64,000, 88,200 and 96,000 Hz).
- Verified integrated loudness: within one LU of `-16 LUFS`.
- Verified encoded true peak: at or below `-0.95 dBTP` (nominal `-1 dBTP` plus `0.05 dB` tolerance).
- Verified duration: the decoded candidate duration within `max(0.25 seconds, 0.5 % of the decoded source)` of the decoded source duration; for AAC the bound is `max(0.25 seconds, 0.5 % of the decoded source, 2048 / source sample rate)`, allowing two AAC frames of priming and padding — an allowance that matters only at the lowest rates. Durations are compared as decoded audio, because a container can advertise the duration of the recording it came from.
- Verified container and codec: MP3 audio in an MP3 container, or AAC audio in an approved MPEG-4/M4A container. The candidate must also decode completely, without diagnostic output.
- Verified chapters: the supported source chapters, with the same count, order and titles and the same start and end times within the tolerance of the source's codec and sample rate (50 milliseconds for AAC/M4A and for MP3 at 44.1 kHz and above, `1105 samples / rate + 5 ms` for the lower MP3 rates). The encode maps them explicitly with `-map_chapters 0`.
- Verified attached artwork: the supported attached picture, with the same presence, the same `attached_pic` disposition and the same payload. The encode maps it explicitly with `-map 0:v:0` and copies it with `-c:v copy`.
- Every FFmpeg input pass (measurement, calibration, encode and verification) restricts protocols to `file` and forces the source's demuxer before `-i`. MOV inputs additionally pass `-enable_drefs 0` and `-use_absolute_path 0` before `-i`.
- The measurement and the verification map the source's one audio stream explicitly (`-map 0:a:0`), like the encode. With an automatic stream selection an attached picture is selected as well, and the reported output timestamp then describes the picture instead of the decoded audio, which made a decorated source fail the duration comparison.

### Result and failures

`prepare_source/3` returns `{:ok, %SoundShelf.Media.Prepared{}}` with the owned relative candidate reference, the sample rate, the channel count, the decoded source and candidate durations, the measured candidate loudness and true peak, the measured source loudness, and the normalization mode (`:linear` or `:dynamic`). It carries no absolute path and no raw diagnostics.

A failure returns a safe reason. Safe reasons include `:invalid_metadata`, `:invalid_reference`, `:unsupported_format` (a codec/container pair outside the approved MP3 and AAC/M4A pairs), `:unsupported_channels`, `:unsupported_sample_rate`, `:unmeasurable_audio` (silent or otherwise unmeasurable audio), `:invalid_measurement`, `:command_failed`, `:timeout`, `:candidate_missing`, `:decode_failed`, `:duration_mismatch`, `:metadata_mismatch`, `:chapter_mismatch`, `:artwork_mismatch` (a dropped or replaced supported attached picture), `:invalid_artwork` (an unreadable picture payload), `:loudness_out_of_range`, `:true_peak_too_high` or `:invalid_candidate_media`. This is not an exhaustive catalogue: safe executable, runner, probe and storage errors also propagate, for example `:executable_not_found`, `:candidate_allocation_failed`, `:output_limit`, `:runner_failed` and `:invalid_media`. Preparation retains the source on success and failure and cleans only failed candidates. Successful source deletion is an explicit later worker decision, never an automatic preparation side effect. A refused candidate cleanup keeps the primary error and logs the generated identity with the safe reason.

### Observed results

Observed on FFmpeg/FFprobe 8.1.1 (Homebrew build with `libmp3lame`), Elixir 1.20.4 and Erlang/OTP 29, using generated 20-second MP3 signals and 12-second AAC/M4A signals:

| Source | Channels | Decoded source duration | Candidate duration | Source loudness | Candidate loudness | Candidate true peak | Normalization |
| --- | --- | --- | --- | --- | --- | --- | --- |
| MP3 mono, 44,100 Hz | 1 | 20.0 s | 20.0 s | -24.36 LUFS | -15.99 LUFS | -8.52 dBTP | linear |
| MP3 stereo, 44,100 Hz | 2 | 20.0 s | 20.0 s | -22.33 LUFS | -16.00 LUFS | -10.05 dBTP | linear |
| AAC mono, 44,100 Hz | 1 | 12.1 s | 12.1 s | -24.02 LUFS | -16.01 LUFS | -3.54 dBTP | linear |
| AAC stereo, 48,000 Hz | 2 | 12.1 s | 12.1 s | -22.05 LUFS | -16.00 LUFS | -9.71 dBTP | linear |
| AAC mono, 8,000 Hz | 1 | 12.1 s | 12.1 s | -24.04 LUFS | -16.00 LUFS | -8.43 dBTP | linear |

Each generated linear preparation in the table ran exactly three FFmpeg invocations, in order: one measurement, one encode and one verification pass. For MP3 the encode ran `libmp3lame`; for AAC it ran the native `aac` encoder at `aac_low` profile into the `ipod` muxer at the requested 64k (mono) and 128k (stereo) rates. Independent restricted `ffprobe` checks of the candidates reported the matching container (`mp3`/`mov`), codec (`mp3`/`aac`), source sample rate and channel layout, the `M4A ` brand for the M4A candidates and the entered title and artist. An independent restricted full decode (`ffmpeg -xerror` to the `null` muxer) exited successfully with no diagnostics. Independent `ebur128` measurements reported -15.7 LUFS (MP3 mono), -15.8 LUFS (MP3 stereo), -15.6 LUFS (AAC mono), -15.9 LUFS (AAC stereo) and -15.4 LUFS (AAC 8,000 Hz mono), with true peaks of -8.5, -10.1, -3.5, -9.7 and -8.4 dBFS. The 8,000 Hz candidate averaged about 25 kbit/s on this fixture: an observed average for this content and rate, neither the requested 64k nor a measured encoder cap. The generated sources carried their own title and artist tags; the candidates carried the entered title and author, so the entered values win.

A retained authorized 61-minute mono speech M4A measuring -21.26 LUFS and -2.17 dBTP forced dynamic AAC normalization. Without calibration the dynamic encode measured below the strict lower loudness gate; with the bounded offset calibration the preparation used one lossy encode and verified at -16.72 LUFS and -2.02 dBTP. A generated peak-constrained mono AAC fixture reproduces that undershoot in the test suite.

For these generated signals the progress-derived decoded-duration observations reported identical 12.1 s values for source and candidate. Independent restricted decodes counted the decoded samples: the non-frame-aligned 44,100 Hz mono source and candidate each decoded to 529,408 samples (the nominal 12-second signal is 529,200, so the AAC sources already carry encoder framing), and the 8,000 Hz source and candidate each decoded to 96,256 samples (nominal 96,000). The two-frame allowance of 2,048 samples therefore bounded the comparison without being exercised on these fixtures. On FFmpeg 8.1.1 the loudnorm progress timestamps quantize upward to the next 0.1 s, which is why sample-derived durations of 12.00 s and 12.03 s still report 12.1 s; that rounding is an observation on these fixtures, not a promised bias for arbitrary inputs, and the progress reports are not exact sample-derived durations. The generated AAC sources were encoded with the same native `aac` encoder the candidate path uses, so they do not exercise third-party M4A encoders.

The sources were still present and byte-identical after preparation.

The same run produced these failures: a silent source returned `:unmeasurable_audio`, a blank title returned `:invalid_metadata`, and a one-millisecond deadline returned `:timeout`. The backend test suite covers the remaining gates with real FFmpeg runs: a corrupt candidate fails with `:decode_failed`, a shortened but decodable candidate with `:duration_mismatch`, a candidate with other tags with `:metadata_mismatch`, an unnormalized candidate with `:loudness_out_of_range`, and a candidate above the peak limit with `:true_peak_too_high`.

Generated M4A sources exercised the same failure gates: a silent AAC source returned `:unmeasurable_audio`, a failed encode `:command_failed` and an encode that ran past its own deadline `:timeout`. Each retained the source and removed only the owned attempt; a refused attempt cleanup kept the primary error and logged `candidate_cleanup_failed` with `reason=unexpected_files`, leaving the unexpected file in place. A real encoded candidate replaced just before verification reached its intended gate: a corrupt one failed `:decode_failed`, a shortened but decodable one `:duration_mismatch`, one carrying other tags `:metadata_mismatch`, and one with a different sample rate or channel count `:invalid_candidate_media`.

Generated M4A files carrying a real external data reference could not reach a test-owned FIFO sentinel at any pass: substituted after valid staging and probing, the alias input failed `:unmeasurable_audio` at measurement, produced a candidate that failed `:decode_failed` when substituted at the encode, and failed `:unmeasurable_audio` again when substituted at verification — each without opening the FIFO. Positive controls confirmed the same alias reaches the sentinel when the MOV restrictions are deliberately absent. A playlist disguised as `.m4a` failed at measurement without contacting a test-owned loopback listener, and reached it only when run unrestricted. These deliberately unrestricted controls act only on generated fixtures and test-owned sentinels and listeners, never on real uploads or remote endpoints. Probing also rejects a raw ADTS AAC stream renamed `.m4a`; that is the checked case, not a broader claim about other AAC containers.

The decorated fixtures, which carry a title, a comment, an album, a genre, a date, a composer, one chapter and an attached picture, were prepared as MP3 and M4A sources with a measurable twelve-second signal. The candidates carried the entered title and artist, the source's `album`, `comment`, `genre`, `date` and `composer`, and the same container, sample rate, channel count and normalized loudness as before. The attached JPEG or PNG picture was copied into the candidate inside the same encode, with the same `attached_pic` disposition and the same payload, and the candidate verification compared that payload with the source's. With a supplied series and source URL, the candidates carried the supplied album and comment instead of the source's own ones, and kept the other supported tags. Each preparation ran one measurement, one encode and one verification pass, and the source stayed in place.

Two controls proved the shared tag comparison instead of only the entered values: a candidate replaced by a real recording that carries the entered title and artist but none of the supported source tags failed with `:metadata_mismatch`, and the same replacement published as the master failed the published-master verification with `:metadata_mismatch` while the master stayed untouched.

Two more controls proved the shared chapter comparison: an encoded candidate whose chapters were dropped right before the verification failed with `:chapter_mismatch`, and a published master whose chapters were dropped failed the published-master verification with `:chapter_mismatch` while the master stayed untouched. In both cases the source was kept.

Two further controls proved the shared artwork comparison the same way: an encoded candidate whose attached picture was dropped right before the verification failed with `:artwork_mismatch`, and a published master whose attached picture was dropped failed the published-master verification with `:artwork_mismatch` while the master stayed untouched. In both cases the source was kept. Two more controls replaced the picture instead of dropping it, with a generated JPEG or PNG of the same codec and a different payload: the replaced candidate and the replaced published master both failed with `:artwork_mismatch`, the source was kept, the failed candidate was removed and the published master stayed unchanged. A generated source with an unsupported attached GIF picture took the warning path instead: the picture was not copied, the audio stayed verified and usable, and the result carried the separate artwork warning without another encode.

### Budgets and boundaries

- The measurement, every calibration pass, the encode and the verification each get their own six-hour deadline, so the preparation budget is the sum of the passes, not a six-hour total. A linear preparation has no calibration pass; a dynamic preparation has at most three. The probe passes keep their own shorter per-invocation deadline. Trusted callers can pass a shorter `timeout:` per call.
- The candidate is private, and preparation publishes nothing by itself: `prepare_source/3` only returns a candidate reference. Publication is a separate storage step (see [Master publication](#master-publication)). Preparation creates no job, serves no download and marks nothing ready. The standalone HLS acquisition produces an owned source for this path and publishes nothing either. The durable import job and the ready master belong to [The import worker](#the-import-worker) and [the transactional acceptance](#the-transactional-acceptance), and the web layer serves a ready master by audiobook ID; none of that is part of preparation.
- Verification describes the supplied recording only. It is no claim that the source contains an entire book.
- The installed FFmpeg 8.1.1 exits with status `0` when `-n` refuses to open an output file that already exists, printing a diagnostic but leaving the file untouched. Preparation relies on `-n` together with the candidate path starting absent inside an exclusively created attempt directory, so no stale file can reach that path here. Hostile same-UID processes and administrators remain outside the ownership model, and the runner still manages direct children rather than a guaranteed process tree.
- No authorized representative local recording was supplied for the original generated-fixture milestone. Those results above come from generated signals, and no candidate was played by hand, so there is no manual playback evidence. The later retained authorized 61-minute speech M4A preparation above is a loudness-calibration result only; it does not add manual playback or end-to-end import/download evidence. Those runs exercised no end-to-end import or download path either; the preparation verification stops at the private candidate.
- Checked with an isolated test partition on the tool versions above: the focused media/probe/storage suite passed 114 tests with seed 812347 and again with seed 764542. `mix compile --warnings-as-errors`, `mix assets.build`, and full `mix ci` also passed, including 230 tests and the format, strict Credo, zero-duplication, and architecture checks. These real-media runs covered both upload staging and producer-independent MP3/M4A source attempts; they did not exercise durable jobs. The standalone HLS acquisition was exercised separately against the authorized recording, as recorded in [HLS acquisition](#hls-acquisition); the generated HLS tests serve generated recordings through `Req.Test` and never contact a public source.

## Master publication

`SoundShelf.Storage` can publish one candidate as the book's master. This is a storage step only: it creates no audiobook and no job, and it marks nothing ready.

- `expected_master_path(reference, title)` returns the deterministic relative master path for the book's immutable title and its source codec, whether or not the master exists. A rerun can therefore look for the expected master before anything was published.
- `publish_master(reference, title, opts)` publishes a candidate. The reference is a `%SoundShelf.Storage.CandidateAttempt{}` struct that carries the owned identity and reserved directory through its nested `%SoundShelf.Storage.Source{}` `source` field (whose codec decides the `.mp3` or `.m4a` extension), the relative `attempt_directory`, and the relative `candidate_reference`. The absolute candidate path is never taken from the caller. `discard_candidate_attempt/2` accepts the same struct and removes only its known candidate and empty attempt directory.
- `resolve_master(reference, opts)` resolves an owned master from a `%SoundShelf.Storage.Master{}` struct (`audiobook_id`, `storage_directory`, `master_path`) and returns its absolute path, or a safe reason such as `:master_missing`, `:not_owned`, `:unsafe_file` or `:invalid_reference`. A plain map is not a master reference.

The basename comes from the sanitized title, while the reserved directory keeps its own collision suffix: a book reserved as `Book (1)` publishes `A. Writer/Book (1)/Book.mp3`.

Publication is an exclusive hard link (`File.ln/2`). The master and the candidate share one inode, and an existing destination is never overwritten. An existing master returns `{:error, :master_exists}`; the caller has to resolve and verify that master before reusing it, because its existence alone is not success. There is no rename or copy fallback, so a filesystem that cannot link fails safely with `:publication_unsupported`.

Before the link, the candidate is checked as an owned, private regular file in a generated attempt directory; afterwards the published file and its directory are synced. A late sync error keeps the linked master, so a later attempt can verify and reuse it. Only the known candidate link and its empty attempt directory are removed, by the ordinary `discard_candidate_attempt/2`; the source, the owner marker and unexpected files are preserved.

Publication does not check the candidate's content. The media verification of a published master is [Published-master verification](#published-master-verification); the worker that publishes, marks ready and cleans up is [The import worker](#the-import-worker).

Observed on generated fixtures only: the ExUnit temporary directory sits on an APFS volume, where the link was created and observed as one inode with two links, and the master still held its bytes after the candidate link was removed. That is an observation for this filesystem, not a promise for every filesystem.

Checked with an isolated test partition: the focused storage suite passed 51 tests and the full suite 242, with `mix compile --warnings-as-errors`, `mix format --check-formatted`, strict Credo, zero-duplication and architecture checks green. The publication cases used generated candidates only; no real input was cleaned up, and no download, job or browser path was exercised.

## Published-master verification

`SoundShelf.Media.verify_published_master/3` verifies a master that was already published, without preparing it a second time. It is a technical operation for a rerun: it allocates no candidate, runs no encoder and changes nothing on disk.

```elixir
alias SoundShelf.Media

{:ok, verified} =
  Media.verify_published_master(
    reference,
    %{title: "The Long Book", author: "A. Writer"},
    root: storage_root
  )

verified.master_reference
#=> "A. Writer/Book (1)/The Long Book.mp3"
```

The reference is the same owned source reference the preparation uses. The master's relative path comes from the book's immutable title and the source codec, so the operation verifies exactly the file the publication step created; the file itself is resolved through `Storage.resolve_master/2`, which refuses a missing, foreign or symlinked master with `:master_missing`, `:not_owned` or `:unsafe_file`.

The retained source is probed and measured again, so the decoded duration and the audio layout come from the source that is still on disk rather than from an earlier run. The master then passes the same strict gate the prepared candidate passes: a complete decode without diagnostic output, the source's codec and container, the source's sample rate and channel count, the expected tags, the supported source chapters, the supported attached picture, the normalized loudness and true peak, and the decoded duration within the same tolerance. A corrupt master fails with `:decode_failed`, a shortened but decodable master with `:duration_mismatch`, a master carrying other tags with `:metadata_mismatch`, a master that lost a supported chapter with `:chapter_mismatch`, and a master that lost the supported attached picture with `:artwork_mismatch`. A failed verification leaves the master and the source untouched.

`metadata` carries the entered `title` and `author` and may carry the library's own optional `series` and `source_url`, like the preparation. The expected tags are the same ones the preparation builds: the entered title and author, the supplied optional values and the supported source tags. A master that dropped a supported source tag fails here with `:metadata_mismatch`, so a rerun cannot accept a master the preparation would have refused. The supported source chapters are compared the same way, so a master that dropped a supported chapter fails here with `:chapter_mismatch`. The supported attached picture is compared the same way, so a master that dropped it fails here with `:artwork_mismatch`. A source with an unsupported picture produces the same separate artwork warning as the preparation, and its audio stays verified. The trusted per-call `before_verification` callback runs immediately before the real check here as well, so a worker can record its activity at the same moment in both paths.

Observed on generated fixtures only: a published MP3 and a published M4A master were each verified again against their retained source with two FFmpeg passes (one measurement of the source, one full decode of the master), no encoder invocation and no candidate attempt directory. A published master of a decorated source whose supported tags survived was verified the same way, and a master whose supported tags were replaced by a recording without them failed with `:metadata_mismatch` and stayed untouched. A published master of a decorated source whose three chapters survived was verified the same way, and a master whose chapters were dropped failed with `:chapter_mismatch` and stayed untouched. No real input was cleaned up, and no download, job or browser path was exercised.

Checked with an isolated test partition: the focused media, probe and storage suite passed 140 tests and the full suite 261, with `mix compile --warnings-as-errors`, `mix format --check-formatted`, strict Credo, zero-duplication and architecture checks green. The published-master cases used generated decorated candidates only; no real input was cleaned up, and no download, job or browser path was exercised.

## Background job queue

The already-installed Oban dependency is initialized, and the import worker runs on the `imports` queue. The acceptance of an upload inserts its job in the same transaction, so an accepted audiobook owns a runnable job.

`config :sound_shelf, Oban` in `config/config.exs` names `SoundShelf.Repo`, selects the Basic engine, declares one `imports` consumer with a limit of one, and sets the lifeline service to a 24-hour rescue window. Oban starts after `SoundShelf.Repo` in the supervision tree, and its tables come from the forward `add_oban` migration on that repo. Ordinary Oban scheduling and backoff apply; the application adds no cron entries, no recovery polling and no cleanup subsystem of its own.

Only one application instance may consume the `imports` queue. Basic engine limits are per node rather than global, so a second consumer on another node would double the concurrency that the limit of one expresses. There is no distributed lock and no cross-node coordination.

The lifeline rescue is time-based. A job that is still `executing` after 24 hours is rescued, which is not proof that its worker died: a genuinely long job can be rescued while it still runs, and the work can then run twice. A rescued job with attempts left becomes `available` again, while a rescued job whose attempts are exhausted is discarded instead. The 24-hour window sits beyond the configured worker deadline, so an ordinary slow job is not rescued, but the duplicate-work risk remains and a rare hard crash still needs operator attention.

Tests run Oban in manual mode (`config/test.exs`). An inserted job is stored and never picked up, so it stays unexecuted until a test explicitly drains it. Development and production databases need `mix ecto.migrate` before the application starts, because Oban refuses to start without its tables.

Checked with an isolated test partition: the focused queue suite passed 7 tests and the full suite 284, with `mix compile --warnings-as-errors`, `mix format --check-formatted`, strict Credo, zero-duplication and architecture checks green. The migration was rolled back and re-applied on the isolated test database only; the development and operator databases were not migrated. No job was executed, so the queue limit is a configured value rather than an observed concurrency.

## The import worker

`SoundShelf.Library.ImportWorker` runs one accepted import from its source to a published, verified master. It is a plain Oban worker on the `imports` queue with three total attempts and a finite whole-worker deadline of 20 hours, which leaves room for the ordinary preparation path of three separate six-hour invocations. The job arguments carry nothing but the audiobook ID; the source path, the storage root and every other technical setting come from the record and from the server's own configuration.

The run branches on the source kind of the record. An upload owns its staged source from the start and keeps it. An HLS import owns no source when it is accepted, so the worker acquires the recording first. There is one preparation path, one publication path, one ready commit and one cleanup path; the source kind only decides where the source comes from. The HLS branch is described in [the HLS import path](#the-hls-import-path) below.

The run is linear and follows the record's own state.

- A failed audiobook is never started. Only the guarded retry action starts a failed audiobook.
- A ready audiobook is already the committed verification decision. The worker resolves its owned master and finishes the pending targeted cleanup. It never encodes again, it never downgrades the record, and it keeps the remaining source when the master is unavailable.
- A processing audiobook is prepared, verified, published, marked ready and only then cleaned up.

For a processing audiobook the worker first looks for the book's deterministic master, even when the record does not name one yet. An existing master is verified in full against the retained source and the book's immutable metadata with `Media.verify_published_master/3`, and is then reused without a new encode. A foreign, symlinked or otherwise invalid master is an actionable failure: it is never overwritten, never deleted and never silently accepted.

When no master exists, the worker records its preparing activity, prepares a candidate from the retained source with the book's approved metadata (the entered title and author, the supplied series and source URL), and records its verifying activity immediately before the real verification through the media module's trusted per-call callback. A practical unsupported artwork case produces a separate artwork warning through the library's own action; it never changes the audio result and never triggers another encode. The verified candidate is published as the book's master, and the audiobook is marked ready.

Every failure before the ready commit keeps the source: a failed verification, a failed publication and a failed ready update all leave the staged source in place. The next ordinary attempt verifies and reuses the published master instead of encoding again.

Only after the verified master and the ready commit does the worker clean up. The known candidate and the known source are removed through the storage module's targeted cleanup, and the retained source reference is cleared with the library's ready-only `clear_upload_source` action. A refused cleanup or a refused clear produces a bounded warning and a successful job: the master stays usable and the source reference stays until a later attempt removes it. An unexpected failure of the cleanup is handled the same way: the job stays successful, the source reference is kept when the deletion is uncertain, and the failure is reported as a bounded warning. Nothing else is ever removed. There is no sweep, no adoption of unknown files and no deletion of anything the worker did not create. A candidate attempt that a failed publication left behind stays behind as an extra link to the same master; no later attempt scans for it.

The worker never changes the audiobook's identity, its approved metadata or its directory. It reports only fixed safe reasons, and a raw diagnostic never reaches the record, the log or the job.

Observed on generated fixtures only: a decorated MP3 and a decorated M4A were each imported to a published master that kept the supported source tags, the supported chapters and the supported attached PNG picture, with the entered title and author winning and the audio encoded exactly once. The master was inspected while the original source still existed, and only then was the source removed. A published master that had lost the picture, the chapters or the tags was refused and the source was kept. A failed ready update left the published master and the source in place, and the next attempt reused that master without a new encode. A master that another attempt published first was verified against the source and reused without a second publication. An unexpected failure of the source cleanup, of the late candidate cleanup of a publication race and of the cleanup inspection each left the job successful, kept the source reference and reported a bounded warning. No real input was cleaned up, and no download or browser path was exercised.

Checked with an isolated test partition: the four import worker test files passed 44 tests and the full suite 571, with `mix compile --warnings-as-errors`, `mix format --check-formatted`, strict Credo, zero-duplication and architecture checks green. The worker ran in the test process against the generated fixtures, and no job was executed through the queue, so no concurrency was observed.

### The HLS import path

An accepted HLS import has no source: the recording is acquired later, by the worker, outside every database transaction.

The worker resolves the book's deterministic master before anything is acquired. Resolving is not verifying: the resolution only answers whether an owned master file is there. The name of the master follows the codec of the source, so a record that has no source yet cannot have a master: the master of an HLS import becomes findable once its recording is acquired.

An existing master is verified in full against the **retained** source of the record and the book's immutable metadata, with the same `Media.verify_published_master/3` an upload uses, and it is then reused without a new encode. The retained source is the baseline the master was prepared from: the verification never replaces it and never acquires the recording under an existing master, so the identity of the master stays stable. When the retained baseline is missing or no longer resolvable, the verification fails safely: the master, the retained source reference and the record stay exactly as they are, no second master is published, nothing is removed and the import waits for a person to inspect it. A foreign, symlinked or otherwise invalid master is an actionable failure in the same way: it is never overwritten, never deleted and never silently accepted.

When no master is published, the source of an HLS import is the retained source when it is still there and a new acquisition when it is absent or no longer resolves. A retry after a failed preparation therefore reuses the acquired source and does not acquire the recording again. The producer owns the attempt it makes: it removes its own scratch and its own failed source, it keeps the reservation, and the worker never removes a source it did not acquire.

An acquisition records the `acquiring` activity first, and only for an HLS import and only when an acquisition actually happens. The recording is acquired with `SoundShelf.HLS.acquire/3`, with the trusted reservation of the record (its own identity and its own directory) and the playlist URL of the record. The producer needs an explicit storage root, so the worker names the effective root of the call: the per-call root of the worker first, the application's own configured root otherwise. There is no other root, no environment switch of the worker and no job argument that carries a path or a technical option.

The acquired source is recorded through the library's own private `record_hls_source` action before it is used, so the source of a processing HLS audiobook is always the source the preparation reads. A refused write is not an ordinary failure: the source may be referenced already, so it is never removed there and the attempt stays behind for a person.

After the source is recorded, the HLS import uses the same preparation, the same cover handling, the same publication, the same ready commit and the same checked cleanup as an upload. The source of both kinds is cleared after the ready commit, with the ready-only `clear_upload_source` action and the targeted cleanup of the storage module.

An acquisition failure is an ordinary import failure. The producer's own reason becomes one fixed, safe reason: `acquisition_unsupported` for a recording outside the supported subset, `acquisition_failed` for everything else, and the existing `storage_not_configured` reason when the storage root is missing, because that one is an operator problem and not a failure of the recording. All three are allowlisted messages of the import path, so the record shows an actionable text and never a URL, a host, a key, a token or a path. The ordinary outcome handling persists them, the record stays processing for a retryable attempt and becomes failed when the job is exhausted.

Observed on generated fixtures only: an unencrypted MP3 recording and an identity AES-128 encrypted AAC recording were each acquired from generated MPEG-TS segments served through `Req.Test`, prepared and published as a verified master with the entered title and author, and their acquired source was removed only after the ready commit. The acquisition was a stream copy and the preparation encoded the audio exactly once. An unsupported master playlist failed the acquisition with the safe reason, kept the reservation and left the import unready, and the ordinary guarded retry finished the import afterwards. A failed preparation kept the acquired source, and the next attempt reused it without requesting the recording again. A published master was verified and reused after a failed ready update, without a new acquisition and without a new encode. A published master whose retained source was gone was not verified by a new recording: the attempt failed safely, the master kept its identity and its bytes, the retained source reference stayed unchanged, no second master was published and neither a further attempt nor a damaged master changed that. An invalid published output with its retained source was refused without an acquisition and without an encode. No public source was contacted, no real recording was acquired and no job was executed through the queue: the worker was invoked directly in the test process, so the automatic queue dispatch of the HLS path is not proven here.

## The transactional acceptance

The `accept_upload` action is transactional, and it commits its record and its import job together. The action's own `after_action` hook inserts the job inside the acceptance transaction on `SoundShelf.Repo`, never after the transaction. The job carries nothing but the audiobook ID; its worker, its queue and its three total attempts are the worker's own defaults.

The job is unique per audiobook identity while the queue still owns it. The uniqueness covers the worker, the queue and the audiobook ID in the job arguments, with an infinite period and the explicit incomplete states `available`, `scheduled`, `executing`, `retryable` and `suspended`. An active job for the same identity is a conflict: the acceptance is refused and the record is rolled back, so an audiobook never owns two active import jobs. A refused insert rolls the record back as well, so a worker never finds a job without its record.

Both refusals are known rejections. The cleanup after the transaction removes the staged source, because nothing was committed. An unknown outcome, such as a database error that cannot say whether the record was written, keeps the staged source and stays an uncertain acceptance, and it is never replayed automatically.

Observed on generated fixtures only: an accepted MP3 and an accepted M4A each committed their record and their job together, and the committed job ran in its own process to a published master with the checked source removed. A refused job insert rolled the record back and left no job, and an active job for the same identity rolled the record back as well. No real input was cleaned up, no job was executed through the queue, and no browser path was exercised.

## The import job outcomes

`SoundShelf.Library.ImportJobEvents` persists the outcome Oban actually recorded. Oban records a failed attempt in the database and then emits the `[:oban, :job, :exception]` event, so the adapter always runs after the outcome was recorded. It is one synchronous handler, attached when the application starts, before the queue starts, and it handles the import worker on the `imports` queue only. Every other worker, queue and event is ignored, and the handler never raises, so the job keeps the outcome Oban recorded.

The telemetry state decides what happens. The `:failure` state is a recorded, retryable failure: the processing-only `record_attempt_error` action stores the bounded error and clears the activity, so the audiobook stays processing while the job waits for its next attempt. The `:discard` state is the terminal outcome: the guarded `mark_failed` action moves the audiobook to failed. The recorded job state is the `discarded` string, while the telemetry state is the `:discard` atom, and the adapter acts on the telemetry state.

Only fixed, allowlisted messages are persisted. A raw exception, a stacktrace, a command output, a path, a job argument and every other piece of metadata never becomes a diagnostic. A reason that is not allowlisted becomes the fixed internal error message, and a recorded timeout becomes the fixed timeout message. A message that was stored on a record outside this allowlist, for example by an operator or by an earlier version, is never handed out: the status read projects it onto the fixed internal error message.

A refused persistence logs a bounded warning, with the event and the audiobook only, and leaves the audiobook where it is. That is the operator-attention case: an audiobook that stays processing needs a person, not a repair loop. The application adds no scan, no timer and no extra process. A late event cannot downgrade a ready audiobook, because both actions are guarded by the persisted state.

Observed on generated fixtures only: three attempts of one accepted import ran through the real Oban engine. The first attempt was recorded as a retryable failure, the job waited for its ordinary backoff, the audiobook stayed processing with its activity cleared, and the second attempt behaved the same way. The third attempt exhausted the job, the recorded job state became `discarded`, the telemetry state was the discard, and only then did the audiobook become failed. A later successful attempt left a ready audiobook ready and recorded no failure at all, so a post-ready cleanup failure never becomes an audio failure. A recorded timeout, an ordinary exception in a retryable attempt and in the exhausted attempt, an unknown reason and a late event each produced a fixed message or no message, and no raw exception, path or command output ever reached the record or the log. A refused persistence and a failing store each produced a bounded warning and left the audiobook where it was.

The timeout mapping is covered with the metadata shape Oban's queue producer emits for a timeout, because a real timeout ends the process that runs the job and cannot be produced inside the test process. The three attempts, the retry wait, the exhaustion and the successful later attempt ran through the real engine with the real worker; the scheduled timestamps of the waiting attempts were the test's own, so no attempt waited for a production backoff.

## The transient execution status

`Library.execution_status/1` reads what the import of one audiobook is really doing. It is the resource's one generic action, and it is read-only: it stores nothing, it creates no job and it changes no record. The status is a snapshot of the moment it is read. The queue acknowledges a job with a short delay, so a status can trail the worker by that delay. It never reports a percentage or an estimate.

The audiobook's own state wins. A ready audiobook is `:ready` and a failed audiobook is `:failed`, whatever the queue still holds for it.

A processing audiobook reports the job the queue owns, which is the job of the real import worker on the `imports` queue for that audiobook ID. An `available` job is `:queued`. An `executing` job is `:running`, and it carries the activity the worker recorded, so the stage is `acquiring`, `preparing` or `verifying`. A `retryable` or a `scheduled` job is `:retry_wait`. A suspended job, and an audiobook without an active job at all, is `:not_running`: that audiobook needs a person, not a repair loop.

The activity never proves that an import runs. Only an executing job does. The activity of an attempt that is over is not reported as current work, and a pruned job history simply leaves the audiobook without an active job.

The status carries bounded fields only: the status, the activity and the error of the audiobook. The error is projected onto the fixed, allowlisted messages of the import path: a known message is kept, and anything else, including a raw diagnostic or a path that a caller stored on the record, becomes the fixed internal error message. The status never carries a job argument, a job error, a stacktrace or a path.

Observed on generated fixtures only: one real queue with one consumer on the `imports` queue ran two accepted uploads. The test held the first import, and the second one stayed `available` in the queue with no attempt, no activity and no master, so it prepared nothing. The release let the held import prepare, verify, publish and clean up for real, and only then did the second import start, after the first one was ready and its job was completed. Both imports finished with a published master that kept the entered title and author, and both staged sources were removed. The scope of that proof is narrow: the queue of that test runs a test-only worker that forwards to the real worker's `perform/2` with the trusted root of the test, so the queue's serial behaviour is observed while the production dispatch of the production worker is not proven there. The production worker is exercised by its own tests.

Checked with an isolated test partition: the focused status, queue and job-event suites passed 30 tests and the full suite 356, with `mix compile --warnings-as-errors`, `mix format --check-formatted`, strict Credo, zero-duplication and architecture checks green.

A rare hard crash of the node remains an operator action, not a repair service. The job of a crashed worker stays `executing` in the database, so the audiobook keeps reporting `:running` with the activity of the lost attempt until the persisted state changes. The status never learns that the worker is gone, and it never reports a percentage or an estimate that would stand in for that knowledge.

The lifeline rescue is time-based and comes after 24 hours. It rescues an eligible job, which means a job with attempts left becomes `available` again and the work can run twice, while a job whose attempts are exhausted is discarded instead. A discarded job leaves the audiobook processing without an active job, which the status reports as `:not_running`: that audiobook is stranded and needs a person. Neither rescue is proof that a worker stopped, and neither is a repair of the audiobook itself.

The operator procedure for such an audiobook: pause the `imports` queue, inspect the audiobook and its jobs, and confirm that no worker and no direct subprocess of the import remains. Then use the standard Oban handling for the identified job only, such as cancelling it or letting the lifeline rescue it. Then bring the audiobook back through the guarded actions: `mark_failed` for a stranded processing audiobook, and the guarded `retry` for a failed one, which starts a fresh import with three attempts. A ready audiobook is never forged, a published master is never deleted and no unknown file is ever removed. The application adds no recovery code, no recovery timer and no scan for stranded imports.

## Supplied-cover fetch and import embedding

`SoundShelf.Media.Cover.fetch/3` is a small Req-based helper that can fetch an HTTPS JPEG/PNG and store it as an exclusive `0600` file (`cover.jpg` or `cover.png`) in a checked, private owned book directory. It caps accumulated response bytes at 10 MiB, samples a 30-second monotonic remaining-time budget between redirects, and applies finite connection, pool, request, and receive timeouts to each hop. These are per-phase limits: an in-flight hop can overrun the nominal 30-second budget, so this is not a total elapsed-time guarantee. It disables automatic redirects and retries, follows at most three redirects manually, and rechecks the HTTPS URL policy at each hop. It rejects non-image media types, non-identity content encodings, oversized images, malformed/truncated basic PNG/JPEG signatures and PNG dimensions outside the basic bounds. Errors are returned as fixed atoms; raw URLs and transport details are not returned or logged. Storage writes and syncs an exclusive private temporary file, publishes it with a same-directory hard link that cannot overwrite an existing cover, removes the temporary link, and syncs the directory. It validates book ownership before writing.

This is deliberately **not full image decoding or a complete SSRF boundary**. Validation only checks basic image signatures/dimensions and terminators; it does not prove full JPEG/PNG conformance, single-frame semantics, or bound decoder aggregate memory. It is not safe to feed these bytes to an unbounded decoder and claim bomb-proof handling. Req performs its own hostname resolution/connection after this helper's URL check, so DNS rebinding/connection-time private-address checks are not prevented; explicit private IP literals are blocked, but that is not DNS pinning. A 10 MiB cap bounds accumulated response data, not every transient transport chunk or process RSS. The operator explicitly accepted these personal-use limits in the [approved supplied-cover design](supplied-cover-design.md), replacing the earlier stronger cover profile without changing HLS's safeguards.

The import worker invokes this helper only for an accepted, immutable supplied cover URL and only when it must prepare a new candidate. On success, storage checks the adjacent private cover reference again, then FFmpeg stream-copies the already verified candidate audio while replacing its attached picture. Before storage may replace the candidate, the remuxed output is checked against the preservation contract: codec, container, sample rate and channel layout unchanged, compressed audio byte-identical, supported tags and chapters preserved, and the exact supplied image payload present. That is not another full decode or normalization measurement. After `Storage.publish_master`, the worker verifies the published master in full against the retained source and immutable metadata before marking the audiobook ready; that full verification is a post-publication backstop before readiness, not a pre-publication gate. This remux does not run a lossy audio encoder. If fetching or remuxing fails, the original verified candidate is published with existing artwork where present, the valid downloaded image is retained when one exists, and a separate fixed cover warning is persisted best-effort; optional cover failures do not fail or retry the audio job. A processing rerun verifies/reuses an already published master and saved cover before any fetch or encode; a ready duplicate only resolves the master and never refetches or re-encodes.

The supplied-cover boundary itself lives in `SoundShelf.Media.Cover` as two narrow entries that take ordinary maps and trusted per-call options. `Cover.obtain/3` reuses a recorded `cover_path`, recovers an eligible adjacent `cover.jpg`/`cover.png` in the book's own directory, and only then runs the bounded fetch. `Cover.verification_path/2` resolves the supplied cover a master verification expects without fetching: it returns the resolved path, `nil` when nothing is expected, or `{:error, :cover_unavailable}` when a recorded cover cannot be resolved, so a saved-but-missing replacement fails closed instead of silently waiving the artwork check. `Storage.resolve_cover` keeps the ownership, privacy and symlink checks for both, and accepts only a `%SoundShelf.Storage.Cover{}` struct (`audiobook_id`, `storage_directory`, `cover_path`) — the same shape `Storage.store_cover/4` returns. Everything deferred stays with the worker: it persists the fetched, failed or recovered cover result and the embed warning through the library's own actions, attempts the remux embed itself, keeps the original-artwork fallback verification, and marks the record ready before the best-effort targeted cleanup runs.

The approved optional cover URL is accepted by the upload form in `backend/lib/sound_shelf_web/live/import_live/new.ex` and used by `backend/lib/sound_shelf/library/import_worker.ex` when the worker prepares a new candidate. Integration evidence still uses `Req.Test` and generated images only; no remote requests or private-service contact are part of verification. C2 is complete under the revised personal-use contract, not the older stronger contract.
