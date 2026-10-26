# SoundShelf backend

An Elixir/Phoenix/Ash application for the [audiobook import initiative](../SPEC.md).

## Implementation status

At the inspected baseline (`a76a3b7`), the backend contains an upload-only audiobook resource, guarded lifecycle actions, and database tests. HLS acquisition, durable import execution, preparation, and the library UI remain to be built under the [backend](../SPEC-audiobook-backend.md) and [web](../SPEC-web-library.md) requirements.

One known implementation gap is that `mark_ready` clears `upload_path` before cleanup. It must retain that reference until deletion succeeds or the owned file is confirmed absent, as required by the [publication/cleanup contract](../SPEC-audiobook-backend.md#publication-and-cleanup).

## Local setup

Prerequisites:

- [mise](https://mise.jdx.dev/) and the repository-pinned Erlang/Elixir tools.
- A running local Postgres service. Development configuration is in [`config/dev.exs`](config/dev.exs): default host `localhost`, role/password `postgres`/`postgres`, database `sound_shelf_dev`. Ensure that role can create the development/test databases, or adjust your local configuration before setup. Do not use these development defaults for deployment.
- FFmpeg and FFprobe on PATH for the planned media workflow and real-media verification. They are external executables, not installed by `mix setup` or the current Mise configuration.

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

Visit `http://localhost:4000`. [`config/runtime.exs`](config/runtime.exs) owns the `PORT` override (default `4000`); development binds loopback. Keep local development local: the development configuration includes debugging tools and disables origin checking. Do not expose this development server as a deployment.

## Checks and media prerequisites

Run from `backend/`, with Postgres available:

```sh
mix compile --warnings-as-errors
mix assets.build
mix test
mix ci
```

`mix test` runs `ash.setup --quiet` before tests and can create/migrate the test database. [`config/test.exs`](config/test.exs) uses `sound_shelf_test` with an optional `MIX_TEST_PARTITION` suffix and the local Postgres role. Tests use the SQL sandbox; do not point this environment at a real collection database.

`mix ci` runs the full quality gate defined in [`mix.exs`](mix.exs); do not weaken it.

Before real-media work, confirm both executables are available:

```sh
ffmpeg -version
ffprobe -version
```

Follow [backend agent instructions](AGENTS.md) when changing the application. See [system design](../docs/system-design.md#deployment-and-access) for later deployment requirements.
