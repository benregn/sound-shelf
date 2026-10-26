# SoundShelf backend

Elixir/Phoenix/Ash application under development. The audiobook resource and lifecycle exist, but the complete HLS/upload processing workflow and extension integration are not yet available. See [implementation status and remaining verification](docs/verification.md), [product scope](../docs/product-descriptions.md), and [backend design](../docs/program-design.md).

## Local setup

Prerequisites:

- Install [mise](https://mise.jdx.dev/); tool versions are pinned in the root `mise.toml`.
- Run a local Postgres server. Development and test connection settings live in [`config/dev.exs`](config/dev.exs) and [`config/test.exs`](config/test.exs): by default they use the local `postgres` role with password `postgres`, and databases `sound_shelf_dev` / `sound_shelf_test` (with a suffix for test partitions). These are local-development defaults, not production credentials.
- The configured database role must be able to create the development/test databases and apply migrations, including database functions.

From the repository root:

```sh
mise install
cd backend
mix setup
mix phx.server
```

`mix setup` fetches dependencies, runs Ash database setup, installs/builds assets, and runs seeds. It changes the local database and downloads build tooling; inspect connection settings first. `mix phx.server` serves [http://localhost:4000](http://localhost:4000); use `iex -S mix phx.server` instead for an interactive shell. Development binds to loopback by default.

FFmpeg/FFprobe are required by the intended media workflow, not by the current placeholder home page. Their real-import integration remains unverified; no deployment procedure is established here.

## Checks

Run from `backend/` with the local test database available:

```sh
mix test
mix ci
```

`mix test` runs Ash database setup before the tests. `mix ci` checks compilation with warnings as errors, formatting, tests, strict Credo, duplicate code, and Reach architecture/smell rules. [`mix.exs`](mix.exs) owns the exact aliases and dependencies.

`mix precommit` is also available, but is mutating: it formats files, unlocks unused dependencies, and runs tests. The repository Lefthook backend hook runs `mix ci` for matching backend files.

## Intended deployment

The agreed deployment is Docker Compose on the existing VM, restricted through Tailscale, with readable mounted audio storage and offsite restic backups operated outside the application. [System design](../docs/system-design.md#docker-compose-on-the-existing-vm) owns these constraints. Local startup does not verify deployment safety or media processing.
