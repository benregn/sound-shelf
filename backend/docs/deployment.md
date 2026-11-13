# Deployment

The backend ships as a release in a container image, next to a database and
the media of the library. The image is built from the [`Dockerfile`](../Dockerfile)
and the deployment is described by [`docker-compose.yml`](../docker-compose.yml).

## Build and start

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

## Environment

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
by the Docker build. The [`.env.example`](../.env.example) file holds
placeholders only.

## Migrations on start

The start script of the release applies the pending migrations before the
server starts, so a container always serves traffic against the schema of its
own release. A failed migration stops the start, and the server never listens.
The command runs the migrations again on every start, which is safe, because
a migration that already ran is not repeated.

An operator can also run the migrations on their own:

```sh
docker compose exec app /app/bin/migrate
```

## The media and the volumes

Compose uses Postgres 18, matching the development environment's major version. The database volume mounts at `/var/lib/postgresql`; the official Postgres 18 image stores its cluster in `/var/lib/postgresql/18/docker`. This is the Postgres 18 volume layout, not the `/var/lib/postgresql/data` layout of older images. Changing an image tag does not upgrade existing database files.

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

## One instance only

The `imports` queue of Oban has one consumer per node, so run exactly one
application instance. A second instance would run a second consumer of the
same queue.

## Health and logs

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

## Backups

A backup needs both the database and the media volume. The database holds the
records and the state of the imports, the media volume holds the audio of the
library. A backup of one without the other loses the audio or the records.

## Notes on the build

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
