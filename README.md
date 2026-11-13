# SoundShelf

A personal audio project with a Chrome extension and an Elixir/Phoenix/Ash backend. The extension extracts helsbib.dk audiobook URLs and metadata without downloading audio.

The [audiobook initiative](SPEC.md) covers durable HLS/upload imports, a web library, and explicit extension submission.

## Development

Install [Nix](https://nixos.org/download/) and [devenv](https://devenv.sh/getting-started/), then enter the environment from the repository root:

```sh
devenv shell
```

[`devenv.nix`](devenv.nix) selects Elixir 1.20 on OTP 29, Node 24, pnpm 12, Postgres 18, FFmpeg 8 (including FFprobe), and native build tools. [`devenv.lock`](devenv.lock) pins the exact packages; commit it with configuration changes. Run `devenv update` deliberately to update those pins. No mise or Homebrew-managed project tools are required.

Start the project-local database in another terminal at the repository root:

```sh
devenv up
```

Then, inside `devenv shell`, bootstrap dependencies, Git hooks, the development database and assets:

```sh
project-setup
cd backend
mix phx.server
```

Entering the shell alone does not install application dependencies, start services or migrate databases. `project-setup` is explicit and changes local state. Run `devenv test` to smoke-test the toolchain, required audio codecs/filter, and a real Postgres connection; it starts and stops services for the test.

### Migrating an existing checkout

Exit any old mise-activated shell and enter `devenv shell`. The environment uses its own Mix home and Postgres data under `.devenv/state/`. Postgres listens only on `127.0.0.1:5433`, with local-only `postgres` / `postgres` credentials; backend development and test configuration read devenv's `PGHOST` and `PGPORT`. If a port is occupied, devenv can allocate another one: start `devenv up` before entering the shell so it receives that port, or use `devenv up --strict-ports` to fail rather than reallocate.

Existing system Postgres data is not moved or modified. `project-setup` creates a fresh `sound_shelf_dev` database in the devenv cluster. To retain old records, use `pg_dump` against the old server and restore into the new cluster explicitly; do not copy a data directory between Postgres major versions. Keep the old cluster until the restored application has been verified. Media files stay where they are; keep your existing `SOUND_SHELF_STORAGE_ROOT` setting.

If cached BEAM artifacts were built with a different OTP or native toolchain, move `backend/_build` aside and rebuild; do not reuse those artifacts across incompatible environments. Native binaries can also remain inside `backend/deps`: if `erlexec` reports that no `exec-port` matches the architecture, run `mix deps.compile erlexec --force` from `backend/` inside the devenv shell, then rerun setup. Existing mise installations and system services can remain installed for other projects.

Use the [extension README](extension/README.md) for setup, Chrome installation, use, and checks, and the [backend README](backend/README.md) for local setup, checks, and media prerequisites.

Each project owns its dependencies and build commands. Git, devenv, editor, Chrome DevTools MCP, and Lefthook configuration stay at the repository root.

## Documentation

- [Initiative scope and capability map](SPEC.md): objectives, scope, and shared boundaries.
- [Backend contract](SPEC-audiobook-backend.md), [web library](SPEC-web-library.md), and [extension submission](SPEC-extension-import.md): requirements and acceptance criteria.
- [Extraction spec](extension/SPEC.md): source-page workflow and safeguards.
- [Architecture](docs/system-design.md): responsibilities and design rationale.
- [Extraction verification](extension/docs/verification.md): recorded checks and remaining gaps.
- [`scripts/install-agent-skills/`](scripts/install-agent-skills/README.md): utility for installing the agent-skills commands, agents, and skills.
- [Yoto developer docs](docs/vendor/yoto/): vendored snapshot of yoto.dev guides, `openapi.json` spec, and GitHub context; refresh via `docs/vendor/yoto/refresh.sh`.
