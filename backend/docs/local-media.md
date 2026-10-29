# Local media

## Staging API

`SoundShelf.Storage.stage_upload/3` copies a trusted server-side upload into a private reservation and probes the copy before returning a relative reference. It creates no audiobook or job, and it performs no normalization: preparation and verification are a separate explicit step, described in [Verified MP3 preparation](#verified-mp3-preparation). There is no upload HTTP endpoint at this boundary.

```elixir
alias SoundShelf.Storage

{:ok, reference} =
  Storage.stage_upload(
    %{path: trusted_upload_path, filename: "book.mp3"},
    %{author: "A. Writer", title: "Book"},
    root: storage_root
  )

{:ok, source_path} = Storage.resolve_upload(reference, root: storage_root)
```

The reference contains a generated UUIDv7 `audiobook_id`, relative `storage_directory`, and relative `upload_path`. Resolution rechecks the owner marker and source. The copy survives removal of the original upload and the staging caller's exit.

Submitted filenames supply only a validated `.mp3` or `.m4a` extension, case-insensitively. Author/title labels become sanitized components capped at 180 UTF-8 bytes, allowing space for collision suffixes. Existing reservations are not adopted or overwritten; retries are bounded to 100 names.

Only trusted application code may supply local paths, executable overrides or test callbacks. Do not pass client-selected technical options to these calls. Storage settings are listed in the [backend README](../README.md#storage-configuration); trusted callers and tests can override `root:` and `max_upload_bytes:` per call. Trusted tests may also inject a directory-sync callback (`sync_directory_fun:`) to exercise a late durability failure.

## Filesystem ownership and failures

Directories are created as `0700`, files as `0600`. Non-sticky ancestors must be application/root-owned and not group/other-writable. Sticky ancestors are accepted only when root-owned. The storage root, book directory, owner marker and source require application ownership and private permissions. Symlinks are refused.

Success requires copy, sync, close and directory-sync checks to pass. Oversized and empty inputs return `:upload_too_large` and `:empty_upload`. A primary copy/validation error survives later close or cleanup failures. A close failure after successful copying cannot return success. A directory-sync failure after a successful copy and probe returns `:sync_failed` and never a staged reference; the primary error survives a refused cleanup. Sync checks depend on the local filesystem; they do not provide a universal power-loss guarantee.

`Storage.discard_upload/2` is only for a reservation known not to have been accepted. Cleanup rechecks ownership and removes only the owned source/marker and an empty book directory. It leaves siblings and unexpected files alone. Failed cleanup retains ownership evidence where needed and logs a generated identity and allowlisted reason without raw paths or diagnostics.

Name-based filesystem checks have check/use gaps. Hostile same-UID processes and administrators are outside this ownership model.

## Container validation and results

Accepted pairs are MP3 audio in MP3 files and AAC audio in approved MPEG-4/M4A containers. Filename and MIME type alone are insufficient.

Probing first autodetects with `-format_whitelist` restricted to the one approved demuxer, then runs a forced-demuxer probe. The independent check rejects wrappers such as WAV containing MP3 audio. FFmpeg rejects disallowed demuxers before their header parser runs ([source](https://github.com/FFmpeg/FFmpeg/blob/n8.1.1/libavformat/demux.c#L286-L323)). Both invocations permit only file protocols and disable MOV external/absolute references. Codec, MPEG-4 brand, output shape and chapter ordering are checked.

`Probe.Stream.sample_rate` is a positive integer for audio, or `nil` for streams without a rate. FFprobe's raw audio rate must still be a positive numeric string, coerced once. Raw chapter maps are preserved; reversed intervals are rejected and equal start/end times are allowed.

## Execution limits

The detection pass uses a 1 MiB format-probe limit, a 5,000,000-byte analysis probe and a 5,000,000-microsecond analysis duration. Each invocation defaults to a 30-second deadline, a 1 MiB stdout limit and a 262,144-byte diagnostic limit. The two sequential invocations each have their own budget and possible termination wait; 30 seconds is not a total `Probe.probe/2` deadline. Failure diagnostics do not escape through the result.

The runner invokes trusted executables with argument arrays, no shell interpolation and null stdin. On timeout, output overflow or caller exit, it signals the managed direct child, waits up to one second after TERM, then up to three seconds after KILL. Missing termination acknowledgement returns a safe runner failure. Linked-owner death cleanup is eventual.

Descendant termination is not guaranteed. In erlexec 2.5.0, leader exit can discard group escalation state, so a TERM-resistant descendant may survive a returned timeout. Do not execute uploaded programs. The runner and media-parser restrictions are not a process-tree or OS sandbox.

The MP3 preparation passes use their own deadline per invocation; see [Verified MP3 preparation](#verified-mp3-preparation).

## Verified MP3 preparation

`SoundShelf.Media.prepare_mp3/3` turns an owned staged MP3 into a private, normalized and verified candidate. It resolves the staged source through `Storage.resolve_upload/2`, probes it, measures its loudness, encodes it once and verifies the encoded file. It creates no audiobook, no job and no publication, and it never marks anything ready.

```elixir
alias SoundShelf.Media

{:ok, prepared} =
  Media.prepare_mp3(
    reference,
    %{title: "The Long Book", author: "A. Writer"},
    root: storage_root
  )

prepared.candidate_reference
#=> "A. Writer/Book/.attempt-<uuid v7>/candidate.mp3"
```

The candidate stays inside the staged reservation's directory: the entered title and author only become the candidate's tags, and never move it.

`metadata` carries exactly the entered `title` and `author`. Both must be non-blank and at most 512 characters, and they become the candidate's title and artist tags. Any other metadata shape is rejected with `:invalid_metadata` instead of being silently ignored, because optional metadata, chapters and artwork are not implemented yet.

The candidate is encoded into an exclusively created attempt directory beneath the owned reservation, at a fixed candidate name that starts absent, so the encoder runs with `-n` and overwrites nothing. The result stays private: it is not a published master, and it is no proof that the source contains an entire book.

### Settings and checks

- Loudness target: `-16 LUFS` integrated, encoded with the FFmpeg `loudnorm` filter at a `-2 dBTP` true-peak target.
- Encoder: `libmp3lame -q:a 2`, one encode, no lossy intermediate. The measurement pass discards the audio through the `null` muxer and writes no file.
- The source sample rate and channel layout are set explicitly on the encode. A source the encoder cannot represent is rejected instead of being resampled.
- Verified integrated loudness: within one LU of `-16 LUFS`.
- Verified encoded true peak: at or below `-1 dBTP`.
- Verified duration: the decoded candidate duration within `max(0.25 seconds, 0.5 %)` of the decoded source duration. Durations are compared as decoded audio, because an MP3 container can advertise the duration of the recording it came from.
- Verified container and codec: MP3 audio in an MP3 container. The candidate must also decode completely, without diagnostic output.

### Result and failures

`prepare_mp3/3` returns `{:ok, %SoundShelf.Media.Prepared{}}` with the owned relative candidate reference, the sample rate, the channel count, the decoded source and candidate durations, the measured candidate loudness and true peak, the measured source loudness, and the normalization mode (`:linear` or `:dynamic`). It carries no absolute path and no raw diagnostics.

A failure returns a safe reason. Safe reasons include `:invalid_metadata`, `:invalid_reference`, `:unsupported_format` (an AAC or other unsupported codec), `:unsupported_channels`, `:unsupported_sample_rate`, `:unmeasurable_audio` (silent or otherwise unmeasurable audio), `:invalid_measurement`, `:command_failed`, `:timeout`, `:candidate_missing`, `:decode_failed`, `:duration_mismatch`, `:metadata_mismatch`, `:loudness_out_of_range`, `:true_peak_too_high` or `:invalid_candidate_media`. This is not an exhaustive catalogue: safe executable, runner, probe and storage errors also propagate, for example `:executable_not_found`, `:candidate_allocation_failed`, `:output_limit`, `:runner_failed` and `:invalid_media`. A failure keeps the staged source and removes only this attempt's files. A refused cleanup keeps the primary error and logs the generated identity with the safe reason.

### Observed results

Observed on FFmpeg/FFprobe 8.1.1 (Homebrew build with `libmp3lame`), Elixir 1.20.4 and Erlang/OTP 29, using generated 20-second signals:

| Source | Channels | Decoded source duration | Candidate duration | Source loudness | Candidate loudness | Candidate true peak | Normalization |
| --- | --- | --- | --- | --- | --- | --- | --- |
| mono, 44,100 Hz | 1 | 20.0 s | 20.0 s | -24.36 LUFS | -15.99 LUFS | -8.52 dBTP | linear |
| stereo, 44,100 Hz | 2 | 20.0 s | 20.0 s | -22.33 LUFS | -16.00 LUFS | -10.05 dBTP | linear |

Each preparation ran exactly three FFmpeg invocations, in order: one measurement, one `libmp3lame` encode and one verification pass. An independent `ffprobe` of the candidate reported the `mp3` container, the `mp3` codec, 44,100 Hz, the source channel layout and the entered title and artist. An independent full decode (`ffmpeg -xerror` to the `null` muxer) exited successfully with no diagnostics. An independent `ebur128` measurement reported -15.7 LUFS (mono) and -15.8 LUFS (stereo) with -8.5 dBFS and -10.1 dBFS true peaks. The generated sources carried their own title and artist tags; the candidates carried the entered title and author, so the entered values win.

The staged sources were still present and byte-identical after preparation.

The same run produced these failures: an AAC source returned `:unsupported_format`, a silent source returned `:unmeasurable_audio`, a blank title returned `:invalid_metadata`, and a one-millisecond deadline returned `:timeout`. The backend test suite covers the remaining gates with real FFmpeg runs: a corrupt candidate fails with `:decode_failed`, a shortened but decodable candidate with `:duration_mismatch`, a candidate with other tags with `:metadata_mismatch`, an unnormalized candidate with `:loudness_out_of_range`, and a candidate above the peak limit with `:true_peak_too_high`.

### Budgets and boundaries

- The measurement, the encode and the verification each get their own six-hour deadline, so the preparation budget is the sum of three, not a six-hour total. The probe passes keep their own shorter per-invocation deadline. Trusted callers can pass a shorter `timeout:` per call.
- The candidate is private. There is no publication, master naming, download, job, HLS or browser path yet, and nothing here marks an audiobook ready.
- Verification describes the supplied recording only. It is no claim that the source contains an entire book.
- AAC/M4A is still staged and probed; it is not prepared.
- The installed FFmpeg 8.1.1 exits with status `0` when `-n` refuses to open an output file that already exists, printing a diagnostic but leaving the file untouched. Preparation relies on `-n` together with the candidate path starting absent inside an exclusively created attempt directory, so no stale file can reach that path here. Hostile same-UID processes and administrators remain outside the ownership model, and the runner still manages direct children rather than a guaranteed process tree.
- No authorized representative local recording was supplied for this milestone. The results above come from generated signals, and no candidate was played by hand, so there is no manual playback evidence.
