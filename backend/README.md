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

The library subscribes to ID-only create/update notifications and periodically refreshes the current Cinder page while connected, preserving pagination and URL guards. A status label comes from the record and its active Oban job; stale activity alone never claims that a worker is running. Reconnect rebuilds the view from backend state. Recorded errors use bounded safe messages, and a cover warning never changes audio readiness or hides a ready download.

## Downloading a master

`GET /audiobooks/:id/download` serves the audiobook's own ready master. The route takes the audiobook ID and nothing else: no path, filename, root or other query parameter is ever read from the request, and the storage stays outside the static file serving. A missing or malformed ID is a 404, an audiobook that is not ready is a 409, and a ready audiobook whose master cannot be served is a 503 with actionable text. The served media type comes from the backend's own upload allowlist.

## Importing an audiobook

`/imports/new` approves one import. The source selector chooses between one local file and one HLS playlist; the other source is inactive, and its field is not part of the submission. The form asks for a title and an author, and for the optional series, source details URL and cover image URL. An HLS import needs its own playlist URL, which is a different URL from the source details: the playlist is fetched by the backend after the approval, and the source details are stored as text and are never fetched. The accepted file types and the upload limit come from the backend's own upload allowlist and its configured limit, and one file is accepted per upload.

Choosing a file or entering a playlist accepts nothing: only an explicit submission starts the import. The page shows that the import is being accepted while it runs and leaves the form once the acceptance is committed, so the audiobook needs no second approval. A refused import keeps its metadata and the invalid field, so it can be corrected; an upload that was already consumed asks for the file again. An unknown outcome is not a refusal: the page says that the result is unknown, links to the library and keeps the reserved files, so the import is never replayed on its own.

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

## Deployment

The backend ships as a release in a container image, next to a database and
the media of the library. The image is built from the [`Dockerfile`](Dockerfile)
and the deployment is described by [`docker-compose.yml`](docker-compose.yml).

### Build and start

```sh
cd backend
cp .env.example .env   # then fill in the values
COMMIT_SHA=$(git rev-parse HEAD) docker compose up -d --build
docker compose ps
```

The `COMMIT_SHA` build argument names the sha of the commit the image is
built from. The health endpoint reports it, so a deployment can be checked
against the commit it was built from. A build without the argument reports
`unknown`.

The application is published on `http://127.0.0.1:4119`. The port comes from
`APP_PORT` in the environment file. Only the loopback of the machine reaches
it, because the application has no authentication of its own: put it behind
the access control of the machine, or behind a reverse proxy that terminates
TLS, before it reaches a network.

The image has no TLS listener: the container answers plain HTTP. A machine
that reaches the application from anything other than the loopback needs a
reverse proxy that terminates TLS in front of it, because the application
redirects a plain request to `https`, and nothing listens there.

Stop the deployment with `docker compose stop` or `docker compose down`. Both
keep the named volumes, so the database and the media of the library survive
an update. `docker compose down --volumes` deletes them and is not part of an
ordinary update.

### Environment

The runtime configuration reads the environment when the release starts. A
missing or invalid value stops the release with a readable error.

| Variable | Required | Meaning |
| --- | --- | --- |
| `DATABASE_URL` | yes | The database, for example `ecto://sound_shelf:secret@db:5432/sound_shelf`. |
| `DATABASE_SSL` | no | `true` (the default) verifies the certificate of the database and its hostname. `false` turns the TLS off, which fits a database on the private network of the same machine. |
| `SECRET_KEY_BASE` | yes | The secret of the session and the cookies. Generate one with `mix phx.gen.secret`. |
| `PHX_HOST` | yes | The hostname the browser uses. |
| `PHX_SCHEME` | no | `https` (the default) or `http` for a server behind a plain HTTP port. |
| `PHX_PORT` | no | The port the browser uses. The default follows the scheme. |
| `PORT` | no | The port the endpoint listens on inside the container. The default is `4000`. |
| `BIND_IP` | no | The address the endpoint binds to. The default is `0.0.0.0`. |
| `POOL_SIZE` | no | The size of the connection pool of the database. The default is `10`. |
| `PHX_SERVER` | no | `true` starts the web server. The start script of the release sets it. |
| `COMMIT_SHA` | no | The sha of the commit the image was built from, reported by `GET /health`. The image build supplies it through the `COMMIT_SHA` build argument; the default is `unknown`. |
| `SOUND_SHELF_STORAGE_ROOT` | yes | The private directory of the library, `/var/lib/sound-shelf/library` in the container. |
| `PLUG_TMPDIR` | yes | The private directory of the temporary upload files, `/var/lib/sound-shelf/uploads` in the container. |

The `.env` file of the deployment holds the secrets and is ignored by git and
by the Docker build. The [`.env.example`](.env.example) file holds
placeholders only.

### Migrations on start

The start script of the release applies the pending migrations before the
server starts, so a container always serves traffic against the schema of its
own release. A failed migration stops the start, and the server never listens.
The command runs the migrations again on every start, which is safe, because
a migration that already ran is not repeated.

An operator can also run the migrations on their own:

```sh
docker compose exec app /app/bin/migrate
```

### The media and the volumes

The media of the library lives in the named volume `media_data`, below
`/var/lib/sound-shelf`. The directory is private (`0700`) and belongs to the
application user of the image (uid `10001`), because the storage module
refuses a directory that another user owns. A named volume that is created
empty inherits the ownership of the image, so a fresh deployment works
without any manual step. A directory that is mounted from the host needs the
same ownership and permissions, or the application stops at startup.

The image carries FFmpeg and FFprobe, which the import pipeline needs. The
distribution package of Debian 14 is used, so no source build is part of the
image.

### One instance only

The `imports` queue of Oban has one consumer per node, so run exactly one
application instance. A second instance would run a second consumer of the
same queue.

### Health and logs

`GET /health` answers `200` with `{"status":"ok","commit":"<sha>"}` when the
database answers and `503` with `{"status":"unavailable","commit":"<sha>"}`
when it does not. The commit is the sha of the source the image was built
from, or `unknown` when the build did not name one, so a deployment can be
checked against the commit it was built from. The endpoint sits outside the
browser pipeline, so it needs no session and no token. The container image
uses it for its own health check, and the compose file checks the same
answer.

```sh
docker compose logs -f app
```

### Backups

A backup needs both the database and the media volume. The database holds the
records and the state of the imports, the media volume holds the audio of the
library. A backup of one without the other loses the audio or the records.

### Notes on the build

The builder image provides Elixir and Erlang, the runner image provides the
release and the media tools. The runner uses Debian 14, because its FFmpeg
package is the first distribution package with the `stats_file` option of the
`loudnorm` filter, which the media pipeline uses. The release is built on
Debian 13 and runs on the newer standard C library of the runner.

On a machine with an Apple processor, the default platform of the Docker
daemon is sometimes `linux/amd64`. The BEAM of such an image does not start
under the emulation of the daemon, so build the image for the platform of the
machine:

```sh
DOCKER_DEFAULT_PLATFORM=linux/arm64 docker compose build
```
