# SoundShelf backend

An Elixir/Phoenix/Ash application for the [audiobook import initiative](../SPEC.md).

## Local setup

Prerequisites:

- [Nix and devenv](../README.md#development) for the repository-pinned Elixir/OTP, Postgres, Node and FFmpeg tools.
- The project-local Postgres service, started with `devenv up` in a separate terminal at the repository root.

From the repository root:

```sh
devenv shell
project-setup
cd backend
mix phx.server
# Alternatively, an interactive server:
# iex -S mix phx.server
```

`project-setup` prepares the private development media directories, installs extension dependencies and Git hooks, installs Hex/Rebar in the project-local Mix home, and runs `mix setup` in `backend/`. `mix setup` installs dependencies, initializes/migrates the database through `ash.setup`, installs/builds assets, and runs seeds. It changes local state; inspect [`mix.exs`](mix.exs) before using it against an existing database.

Postgres runs from devenv's project-local cluster (`.devenv/state/postgres`) and connections use its `PGHOST`/`PGPORT`; see the [root README](../README.md#multiple-worktrees). Visit the URL printed at startup: normally `http://localhost:4000`, but devenv allocates a free `PORT` when the port is taken.

## Library and audiobook detail

`/audiobooks` lists audiobooks newest-first in fixed 20-item pages; the shared read action caps any requested page at 50 items. Visible rows show live upload execution labels and separate cover availability/warnings. One bounded status projection reads active jobs only for the records on the current Cinder page. `/audiobooks/:id` shows approved metadata and live import status, permits retry only for failed imports, and offers a download only for a ready master.

The library subscribes to ID-only create/update notifications and periodically refreshes the current Cinder page while connected, preserving pagination and URL guards. A status label comes from the record and its active Oban job; stale activity alone never claims that a worker is running. Reconnect rebuilds the view from backend state. Recorded errors use bounded safe messages, and a cover warning never changes audio readiness or hides a ready download.

## Downloading a master

`GET /audiobooks/:id/download` serves the audiobook's own ready master. The route takes the audiobook ID and nothing else: no path, filename, root or other query parameter is ever read from the request, and the storage stays outside the static file serving. A missing or malformed ID is a 404, an audiobook that is not ready is a 409, and a ready audiobook whose master cannot be served is a 503 with actionable text. The served media type comes from the backend's own upload allowlist.

## Yoto delivery

Ready audiobooks can be sent to Yoto from the detail page when the optional Yoto integration is configured. The integration uses a public PKCE client, three `SOUND_SHELF_YOTO_*` environment variables, one serial `yoto` queue consumer, bounded ordinary retry for known-safe failures, and shell-only operator recovery for uncertain playlist creation. Downloads and the master file are unchanged by delivery. See the [Yoto provider contract and operations runbook](docs/yoto.md#operations-runbook-174) for setup, limits, key handling, safe retry and the tested recovery procedure.

## Importing an audiobook

`/imports/new` approves one import. The source selector chooses between one local file and one HLS playlist; the other source is inactive, and its field is not part of the submission. The form asks for a title and an author, and for the optional series, source details URL and cover image URL. An HLS import needs its own playlist URL, which is a different URL from the source details: the playlist is fetched by the backend after the approval, and the source details are stored as text and are never fetched. The accepted file types and the upload limit come from the backend's own upload allowlist and its configured limit, and one file is accepted per upload.

Choosing a file or entering a playlist accepts nothing: only an explicit submission starts the import. The page shows that the import is being accepted while it runs and leaves the form once the acceptance is committed, so the audiobook needs no second approval. A refused import keeps its metadata and the invalid field, so it can be corrected; an upload that was already consumed asks for the file again. An unknown outcome is not a refusal: the page says that the result is unknown, links to the library and keeps the reserved files, so the import is never replayed on its own.

The temporary path of an upload never reaches the form parameters or the import job: the job carries the audiobook ID and nothing else. Acceptance commits the audiobook and runnable job together. The single `imports` consumer runs independently of the browser; closing the page does not stop it. This queue is configured for one consumer per application node, so run only one queue-consuming node.

## Checks and media prerequisites

Run from `backend/` inside `devenv shell`, with `devenv up` running:

```sh
mix compile --warnings-as-errors
mix assets.build
mix ci
```

`mix ci` runs the quality checks defined in [`mix.exs`](mix.exs). Tests use `sound_shelf_test` (with an optional `MIX_TEST_PARTITION` suffix). The test alias runs `ash.setup`; a separate `mix setup` is not needed for validation.

`mix ci` also runs the JavaScript hook tests in `test/js/` through the repository's devenv-pinned Node:

```sh
node --test test/js/*_test.mjs
```

The devenv environment supplies FFmpeg and FFprobe, including MP3/AAC encoding and the `loudnorm` filter. Before real-media work, confirm both executables are available:

```sh
ffmpeg -version
ffprobe -version
```

## Mix test partitions

Mix can split tests across four processes: run `mix test --partitions 4 --seed SEED` once for each `MIX_TEST_PARTITION=1`…`4`, with a distinct `MIX_BUILD_PATH` for each; test databases and storage roots are partition-suffixed by default. Budget database connections and CPU across all four processes, and avoid overlapping runs that share their test resources.

Temporary test directories use `System.tmp_dir()` by default. Set `SOUND_SHELF_TEST_TMP` to choose another writable base directory; individual directories are isolated and removed after their tests.

## Storage configuration

- `SOUND_SHELF_STORAGE_ROOT`: absolute directory outside `priv/static`, required in production. In devenv, development falls back to `SOUND_SHELF_DEV_STORAGE_ROOT` (`.devenv/state/media`), prepared privately by `project-setup`. Tests ignore that development fallback and keep their partitioned storage. An explicit `SOUND_SHELF_STORAGE_ROOT` overrides the default.
- `SOUND_SHELF_MAX_UPLOAD_BYTES`: positive integer; defaults to 1,073,741,824 bytes (1 GiB).
- `PLUG_TMPDIR`: the directory of the temporary upload files. Devenv development falls back to `SOUND_SHELF_DEV_UPLOAD_ROOT` (`.devenv/state/uploads`); tests and production do not use that fallback. Plug writes an uploaded file there before the application reads it, so the directory holds private media. It must be a canonical path without symbolic links, owned by the application user and private (`0700`); the private directory also keeps the files that Plug creates inside it private, because Plug creates them with the permissions of the machine. The application creates the directory when it is missing and refuses to start when it cannot be used safely. Production requires the variable; development and test use a private directory below the temporary directory of the system.

  Prepare one with:

  ```sh
  install -d -m 0700 /var/lib/sound-shelf/uploads
  export PLUG_TMPDIR=/var/lib/sound-shelf/uploads
  ```

See [local media](docs/local-media.md) for upload staging, the shared local-source and verified MP3/AAC preparation APIs, supported formats, filesystem ownership rules, and execution limits.

## HLS source availability

`SoundShelf.HLS.acquire/3` acquires one completed HLS recording into an owned local source. It needs the same storage root as the upload path, the FFmpeg/FFprobe prerequisites above, and HTTPS reachability to the source host. The fetch policy is ordinary HTTPS URL validation: a playlist, key or segment URL is accepted when it is an HTTPS URL with a nonempty hostname, no userinfo and either no port or the default port 443, and it is refused otherwise. The client is not tied to a particular source or host and there is no host allowlist. Every request uses the ordinary certificate and hostname verification of the `Req`/`Mint` stack. It is not an address-level control: it does not resolve, pin or inspect addresses, and it does not follow redirects. The client never uses a browser session or any other authentication.

The acquisition is standalone. It creates no resource, no job and no endpoint, publishes nothing, and its owned source can be handed to the same preparation path as an upload. See [HLS acquisition](docs/local-media.md#hls-acquisition) for the supported subset, the finite limits, the cleanup behavior and the observed result on the authorized recording.

## Deployment

The backend ships as a release in a container image, next to a database and
the media of the library. See [deployment](docs/deployment.md) for the build,
the environment of the release, the health endpoint and the operations of the
deployment.
