# Local media

## Staging API

`SoundShelf.Storage.stage_upload/3` copies a trusted server-side upload into a private reservation and probes the copy before returning a relative reference. It creates no audiobook or job and performs no normalization or master publication. There is no upload HTTP endpoint at this boundary.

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
