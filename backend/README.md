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

## Library and audiobook detail

`/audiobooks` lists audiobooks newest-first in fixed 20-item pages; the shared read action caps any requested page at 50 items. Visible rows show live upload execution labels and separate cover availability/warnings. One bounded status projection reads active jobs only for the records on the current Cinder page. `/audiobooks/:id` shows approved metadata and live import status, permits retry only for failed imports, and offers a download only for a ready master.

The library subscribes to ID-only create/update notifications and periodically refreshes the current Cinder page while connected, preserving pagination and URL guards.

The detail page re-reads its audiobook and its execution status whenever the audiobook's topic announces a change. Import job transitions are announced through a commit-aware relay on Oban's Postgres notifier: a change announces only after its transaction commits, a rolled-back change announces nothing, and the hint carries the audiobook ID and nothing else. Announcements are lossy refresh hints — the detail page polls nothing and delivery is not guaranteed — so a missed hint is reconciled only by the next announcement, a reconnect or a reload. One administrative limit is accepted: a bulk delete announces the jobs its span-start snapshot saw, and a matching job inserted between the snapshot and the delete can go unannounced.

A status label comes from the record and its active Oban job; stale activity alone never claims that a worker is running. Reconnect rebuilds the view from backend state. Recorded errors use bounded safe messages, and a cover warning never changes audio readiness or hides a ready download.

## Downloading a master

`GET /audiobooks/:id/download` serves the audiobook's own ready master. The route takes the audiobook ID and nothing else: no path, filename, root or other query parameter is ever read from the request, and the storage stays outside the static file serving. A missing or malformed ID is a 404, an audiobook that is not ready is a 409, and a ready audiobook whose master cannot be served is a 503 with actionable text. The served media type comes from the backend's own upload allowlist.

## Uploading an audiobook

`/imports/new` approves one local upload. The form asks for a title and an author, and for the optional series and source details URL. The source details are stored as text and are never fetched. The accepted file types and the upload limit come from the backend's own upload allowlist and its configured limit, and one file is accepted per upload.

Choosing a file accepts nothing: only an explicit submission stages the file into the private storage and starts the import. The page shows that the upload is being accepted while the file is staged, leaves the form once the acceptance is committed, keeps the metadata and asks for the file again when the upload is refused, and keeps the uploaded file and links to the library when the outcome of the acceptance is unknown.

The temporary path of an upload never reaches the form parameters or the import job: the job carries the audiobook ID and nothing else. Acceptance commits the audiobook and runnable job together. The single `imports` consumer runs independently of the browser; closing the page does not stop it. This queue is configured for one consumer per application node, so run only one queue-consuming node.

## Checks and media prerequisites

Run from `backend/`, with Postgres available:

```sh
mix compile --warnings-as-errors
mix assets.build
mix ci
```

`mix ci` runs the quality checks defined in [`mix.exs`](mix.exs). Tests use `sound_shelf_test` (with an optional `MIX_TEST_PARTITION` suffix). The test alias runs `ash.setup`; a separate `mix setup` is not needed for validation.

Before real-media work, confirm both executables are available:

```sh
ffmpeg -version
ffprobe -version
```

## Storage configuration

- `SOUND_SHELF_STORAGE_ROOT`: absolute directory outside `priv/static`, required in production. Without it, development/tests can start but upload staging is unavailable.
- `SOUND_SHELF_MAX_UPLOAD_BYTES`: positive integer; defaults to 1,073,741,824 bytes (1 GiB).
- `PLUG_TMPDIR`: the directory of the temporary upload files. Plug writes an uploaded file there before the application reads it, so the directory holds private media. It must be a canonical path without symbolic links, owned by the application user and private (`0700`); the private directory also keeps the files that Plug creates inside it private, because Plug creates them with the permissions of the machine. The application creates the directory when it is missing and refuses to start when it cannot be used safely. Production requires the variable; development and test use a private directory below the temporary directory of the system.

  Prepare one with:

  ```sh
  install -d -m 0700 /var/lib/sound-shelf/uploads
  export PLUG_TMPDIR=/var/lib/sound-shelf/uploads
  ```

See [local media](docs/local-media.md) for upload staging, the shared local-source and verified MP3/AAC preparation APIs, supported formats, filesystem ownership rules, and execution limits.

## HLS source availability

`SoundShelf.HLS.acquire/3` acquires one completed HLS recording into an owned local source. It needs the same storage root as the upload path, the FFmpeg/FFprobe prerequisites above, and HTTPS reachability to the source host. The fetch policy is ordinary HTTPS URL validation: a playlist, key or segment URL is accepted when it is an HTTPS URL with a nonempty hostname, no userinfo and either no port or the default port 443, and it is refused otherwise. The client is not tied to a particular source or host and there is no host allowlist. Every request uses the ordinary certificate and hostname verification of the `Req`/`Mint` stack. It is not an address-level control: it does not resolve, pin or inspect addresses, and it does not follow redirects. The client never uses a browser session or any other authentication.

The acquisition is standalone. It creates no resource, no job and no endpoint, publishes nothing, and its owned source can be handed to the same preparation path as an upload. See [HLS acquisition](docs/local-media.md#hls-acquisition) for the supported subset, the finite limits, the cleanup behavior and the observed result on the authorized recording.
