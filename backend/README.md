# SoundShelf backend

An Elixir/Phoenix/Ash application for the [audiobook import initiative](../SPEC.md).

## Local setup

Prerequisites:

- [mise](https://mise.jdx.dev/) and the repository-pinned Erlang/Elixir tools.
- A running local Postgres service.

From the repository root:

```sh
mise install
cd backend
mix setup
mix phx.server
# Alternatively, an interactive server:
# iex -S mix phx.server
```

`mix setup` installs dependencies, initializes/migrates the database through `ash.setup`, installs/builds assets, and runs seeds. It changes local state; inspect [`mix.exs`](mix.exs) before using it against an existing database.

Visit `http://localhost:4000`.

## Checks and media prerequisites

Run from `backend/`, with Postgres available:

```sh
mix compile --warnings-as-errors
mix assets.build
mix ci
```

`mix ci` runs the full quality gate defined in [`mix.exs`](mix.exs). Tests use the configured `sound_shelf_test` database (with an optional `MIX_TEST_PARTITION` suffix). `mix test` invokes `ash.setup` through its alias; do not run broad `mix setup` against operator data as a test prerequisite.

The focused local-media/storage checks are:

```sh
mix test test/sound_shelf/storage_test.exs test/sound_shelf/media/probe_test.exs --seed 812347
mix test test/sound_shelf/storage_test.exs test/sound_shelf/media/probe_test.exs --seed 764542
```

Before real-media work, confirm both executables are available:

```sh
ffmpeg -version
ffprobe -version
```

## Trusted local-upload staging

`SoundShelf.Storage.stage_upload/3` copies a trusted server-side upload into a private reservation and probes the copy before returning a relative reference. It does not create an audiobook, enqueue a job, normalize audio, or publish a master. No upload HTTP endpoint is provided by this boundary.

- `SOUND_SHELF_STORAGE_ROOT` must be absolute and outside `priv/static`. Production requires it; development/tests may boot without it, but staging then fails safely.
- `SOUND_SHELF_MAX_UPLOAD_BYTES` defaults to **1,073,741,824 bytes (1 GiB)** and must be a positive integer. Per-call `root:` and `max_upload_bytes:` options support trusted callers and isolated tests.
- Submitted filenames supply only a validated `.mp3` or `.m4a` extension, case-insensitively. Author/title labels are normalized and sanitized into single components, capped at 180 UTF-8 bytes with room for collision suffixes. Existing reservations are not adopted or overwritten; reservation retries are bounded to 100 names.
- Directories are created as `0700`, files as `0600`. Non-sticky ancestors must be application/root-owned and not group/other-writable. Sticky ancestors are accepted only when root-owned. Storage root, book directory, owner marker and source still require application ownership and private permissions. Symlinks are refused.

A trusted Elixir caller can use:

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

The reference contains a generated UUIDv7 `audiobook_id`, relative `storage_directory`, and relative `upload_path`. Resolution rechecks the private owner marker and source. The copied source survives removal of the original upload and the staging caller's exit. Only trusted application code may supply local paths, executable overrides or test callbacks; never pass client-selected technical options through to these calls.

Staging returns only after ordinary copy, sync, close and directory-sync checks succeed. Oversized and empty inputs return `:upload_too_large` and `:empty_upload`. A primary copy/validation error survives later close or cleanup failures; a close failure after successful copying cannot return success. This is a checked local-filesystem durability boundary, not a universal power-loss guarantee.

`Storage.discard_upload/2` is only for a reservation known not to have been accepted. Cleanup rechecks ownership and removes only the owned source/marker and an empty book directory, never siblings or unexpected files. Failed cleanup retains ownership evidence where needed and logs a generated identity and allowlisted reason, not raw paths or diagnostics. Name-based filesystem checks still have check/use gaps; hostile same-UID processes or administrators are outside this ownership model. The broader T2 fault/race matrix remains incomplete.

## Media validation and execution limits

Only MP3 audio in MP3 files and AAC audio in approved MPEG-4/M4A containers are accepted. A filename or MIME type is not content proof. Each probe first autodetects with `-format_whitelist` restricted to the one approved demuxer, then runs the existing forced-demuxer probe. FFmpeg rejects a disallowed detected demuxer before its header parser runs ([source](https://github.com/FFmpeg/FFmpeg/blob/n8.1.1/libavformat/demux.c#L286-L323)); this rejects WAV-wrapped MP3 without a signature scan through arbitrary metadata.

Both invocations allow only file protocols, and MOV external/absolute references are explicitly disabled. Codec, MPEG-4 brand, output shape and chapter ordering are validated. Generated MP3/M4A, artwork/chapters, HLS/concat sentinels and MOV external-reference controls are covered by real-tool tests against FFmpeg/FFprobe 8.1.1. These restrictions are not a native-parser sandbox.

The detection pass uses a 1 MiB format-probe limit, 5,000,000-byte analysis probe and 5,000,000-microsecond analysis duration. Each invocation has a default 30-second deadline, 1 MiB stdout limit and 262,144-byte diagnostic limit. There are two sequential invocations, each with its own budget and possible termination wait; 30 seconds is not a total `Probe.probe/2` deadline. Failure diagnostics do not escape through the result.

`Probe.Stream.sample_rate` is an integer or `nil`: audio rates are positive integers; artwork without a rate has `nil`. FFprobe's raw JSON still must provide a positive numeric **string** for an audio rate, which is coerced once. Raw chapter maps remain preserved; reversed intervals are rejected and equal start/end times are allowed.

### Accepted process-lifetime boundary

The runner invokes trusted executables with argument arrays, no shell interpolation and null stdin. On timeout, output overflow or caller exit it signals the managed **direct child**, waits up to one second after TERM, then up to three seconds after KILL. Missing termination acknowledgement returns a safe runner failure. Linked-owner death cleanup is eventual and tested with OS-level checks; managed erlexec shutdown is tested in an isolated VM.

**Descendant termination is not guaranteed.** In erlexec 2.5.0, leader exit can discard group escalation state; a TERM-resistant descendant may survive a returned timeout. The operator accepted this narrower direct-child guarantee for the personal application rather than maintaining custom native containment. Do not execute uploaded programs or describe this runner as process-tree containment or an OS sandbox.
