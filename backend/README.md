# SoundShelf backend

An Elixir/Phoenix/Ash application. The current baseline contains an upload-only audiobook resource, guarded lifecycle actions, and database tests. HLS acquisition, durable import execution, preparation, and library UI are approved work, not complete features. See the [initiative](../SPEC.md), [backend contract](../SPEC-audiobook-backend.md), [web requirements](../SPEC-web-library.md), and [architecture](../docs/system-design.md).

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

Visit `http://localhost:4000`. [`config/runtime.exs`](config/runtime.exs) owns the `PORT` override (default `4000`); development binds loopback. Keep local development local: the development configuration includes debugging tools and disables origin checking. It is not an implementation of the restricted deployment boundary or proof that the approved browser protections have been delivered.

## Checks and media prerequisites

Run from `backend/`, with Postgres available:

```sh
mix compile --warnings-as-errors
mix assets.build
mix test
mix ci
```

`mix test` runs `ash.setup --quiet` before tests and can create/migrate the test database. [`config/test.exs`](config/test.exs) uses `sound_shelf_test` with an optional `MIX_TEST_PARTITION` suffix and the local Postgres role. Tests use the SQL sandbox; do not point this environment at a real collection database.

`mix ci` checks compilation with warnings as errors, formatting, tests, strict Credo, zero duplicate-code clones, and architecture/smell rules. Do not weaken these gates. Command definitions live in `mix.exs`; their inclusion here is not evidence of passing results.

Before real-media work, confirm both executables are available:

```sh
ffmpeg -version
ffprobe -version
```

Fixtures/builds do not replace the real HLS, upload, browser, and master-playback checks in the capability specs. Record chosen encoder/tag/limit defaults and observed results without signed URLs, credentials, or private paths. The exceptional hard-crash operator procedure is still an implementation deliverable; do not invent recovery commands without the completed worker/storage design.

## Working boundaries

Follow [backend agent instructions](AGENTS.md), including Ash action/authorization rules and PhoenixTest for LiveView tests. Code, configuration, migrations, and Ash snapshots own current declarations; specs own intended behavior and external contracts.

Deployment, Docker Compose, Tailscale policy configuration, restic, backup, and restore are not part of this implementation effort. Their agreed requirements remain in [system design](../docs/system-design.md#deployment-and-access); these local commands do not deliver or verify them.
