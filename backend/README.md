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

`mix ci` runs the full quality gate defined in [`mix.exs`](mix.exs).

Before real-media work, confirm both executables are available:

```sh
ffmpeg -version
ffprobe -version
```

### Local-media probe (T1)

`SoundShelf.Media.Probe.probe/2` is a technical boundary for a **trusted staged local path**, not an upload endpoint. It returns bounded media information (codec/container, duration, streams, tags, chapters and attached artwork) or a safe error atom. It does not establish path ownership, stage bytes, create records or start imports; those belong to subsequent tasks.

`SoundShelf.Media.UploadFormats.all/0` owns the format allowlist. MP3 requires MP3 audio. M4A requires AAC audio and an MPEG-4 brand (`M4A `, `M4B `, `isom`, `iso2`, `mp41` or `mp42`); the shared MOV demuxer name alone also admits QuickTime/3GP, so it is insufficient. Unknown brands fail closed. Ordinary video tracks, multiple audio streams, unsupported codecs and malformed probe data are rejected. Filename extensions select the forced demuxer, not proof of content; client MIME is not consulted.

Per-call options (never global test configuration):

- `:timeout`: 30,000 ms of child execution by default; expiry begins termination even if output continues arriving.
- `:output_limit`: 1,048,576 bytes of probe JSON.
- `:diagnostic_limit`: 262,144 bytes of captured diagnostics. Overflow of either stream fails the probe; failure output is discarded rather than persisted/logged with private paths or URL tokens.
- `:executable`: trusted FFprobe executable override; otherwise resolve `ffprobe` on the server's PATH. Prefer the actual binary in deployment over a tool-manager shim.

`SoundShelf.Media.Runner` uses the user-approved **erlexec 2.5.0** native process manager, with argv arrays, null stdin, a separate process group and linked child ownership. It runs as the application user: no sudo, SUID, capabilities or user switching. Its child environment is cleared except `HOME`, `PATH` and fixed `SHELL=/bin/sh` (required by erlexec and local tool-manager shims); no shell is invoked by the runner. Building erlexec requires a C++ compiler and Rebar3.

Timeout/caller-exit cleanup sends TERM through the owned erlexec handle, escalates to KILL after one second, and waits up to three further seconds for the native exit acknowledgement. Launch coordination also has erlexec's finite call timeout. A runner failure is an error, never a successful probe. Direct signals avoid an observed erlexec 2.5.0 `stop/1` race with short-lived commands that could lose exit acknowledgement. Native linked ownership remains the backup for abrupt runner death; graceful dependency shutdown is checked in an isolated VM (erlexec's supervisor allows ten seconds for shutdown). Hard-killing the entire application/OS is not a promised recovery mechanism.

Local-read isolation combines forced `mp3`/`mov` demuxers, `-protocol_whitelist file`, and MOV `-enable_drefs 0 -use_absolute_path 0`. External-alias warnings are rejected, not accepted as usable audio. The protocol allowlist alone is **not** the isolation guarantee, nor is this a general OS sandbox. Preserve these controls when adding processing commands. The reviewed upstream paths are [FFmpeg 8.1.1 MOV](https://github.com/FFmpeg/FFmpeg/blob/n8.1.1/libavformat/mov.c) (`enable_drefs` gates `mov_open_dref`) and [MP3](https://github.com/FFmpeg/FFmpeg/blob/n8.1.1/libavformat/mp3dec.c). [erlexec's API/source](https://github.com/saleyn/erlexec) documents child ownership and native execution.

Run `mix test test/sound_shelf/media/probe_test.exs` with FFmpeg/FFprobe available; no media tests are skipped. Async tests use ExUnit `:tmp_dir`, real generated MP3/AAC/ALAC/QuickTime files, chapters/artwork, hostile aliases/concat/HLS, owned FIFO sentinels and a test-owned loopback listener. Positive controls prove the hostile fixtures attempt reads/connections when unconstrained. Removing the forced demuxer makes the concat/symlink sentinel test fail. Lifecycle tests verify actual OS termination, including a TERM-resistant child, caller exit and isolated application shutdown. Re-run this suite when changing FFmpeg or erlexec versions.
