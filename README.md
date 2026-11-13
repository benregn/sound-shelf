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
# The URL is printed at startup; devenv allocates PORT (normally 4000).
```

Entering the shell alone does not install application dependencies, start services or migrate databases. `project-setup` is explicit and changes local state. It prepares private media and upload directories under `.devenv/state/`; existing directories with unsafe permissions or symlink paths are refused, not repaired. Explicit `SOUND_SHELF_STORAGE_ROOT` and `PLUG_TMPDIR` settings take precedence. Devenv's defaults use development-only variables so tests keep their partition-specific storage and production still requires explicit settings.

After setup, you can manage Phoenix with `devenv processes start phoenix` instead of running Mix manually. Phoenix is not auto-started by `devenv up`, so a fresh checkout can install dependencies first. Its HTTP port and LiveDebugger's separate port are allocated by devenv; manual `mix phx.server` inside the shell uses the same settings.

Run `devenv test` to smoke-test the toolchain, private-storage safeguards, required audio codecs/filter, and a real Postgres connection; it starts and stops services for the test. With Postgres running, `devenv shell project-check` runs setup plus the full backend and extension checks. The [Linux CI workflow](.github/workflows/ci.yml) runs the equivalent checks on every PR and push to `main`: extension, backend quality, and four isolated Mix test partitions run as parallel jobs. The devenv CLI is pinned; partition-specific dependency/build caches are keyed by OS, architecture, toolchain and Mix inputs. Postgres data and media are never cached.

### Migrating an existing checkout

Exit any old mise-activated shell and enter `devenv shell`. The environment uses its own Mix home and Postgres data under `.devenv/state/`. Postgres listens only on `127.0.0.1:5433`, with local-only `postgres` / `postgres` credentials; backend development and test configuration read devenv's `PGHOST` and `PGPORT`. If a port is occupied, devenv can allocate another one: start `devenv up` before entering the shell so it receives that port, or use `devenv up --strict-ports` to fail rather than reallocate.

Existing system Postgres data is not moved or modified. `project-setup` creates a fresh `sound_shelf_dev` database in the devenv cluster. To retain old records, use `pg_dump` against the old server and restore into the new cluster explicitly; do not copy a data directory between Postgres major versions. Keep the old cluster until the restored application has been verified. Media files stay where they are; keep your existing `SOUND_SHELF_STORAGE_ROOT` setting.

If cached BEAM artifacts were built with a different OTP or native toolchain, move `backend/_build` aside and rebuild; do not reuse those artifacts across incompatible environments. Native binaries can also remain inside `backend/deps`: if `erlexec` reports that no `exec-port` matches the architecture, run `mix deps.compile erlexec --force` from `backend/` inside the devenv shell, then rerun setup. Existing mise installations and system services can remain installed for other projects.

Use the [extension README](extension/README.md) for setup, Chrome installation, use, and checks, and the [backend README](backend/README.md) for local setup, checks, and media prerequisites.

Each project owns its dependencies and build commands. Git, devenv, editor, Chrome DevTools MCP, and Lefthook configuration stay at the repository root.

### Multiple worktrees

Each worktree has its own Postgres cluster, Mix home, private media/uploads, and generated assets under its own directories. Database names can stay `sound_shelf_dev` and `sound_shelf_test` because the clusters are separate. Do not share `backend/_build`, `.devenv`, or media directories between worktrees.

Start `devenv up` in each worktree before entering its shell, then run `project-setup`. Devenv allocates free Postgres, Phoenix and LiveDebugger ports. Use the printed Phoenix URL (or `echo "$PORT"` inside that worktree's shell); extension builds must target that URL too. If a shell was already open when ports changed, exit and re-enter it. Stop each worktree's services with `devenv processes down` before removing it. Your personal `devenv hook zsh` handles automatic activation; no `.envrc` is required.

The [Postgres 18 template-cloning approach](https://paagman.dev/postgres-18-database-per-worktree/) is useful for large seeded databases on a shared cluster. We currently create empty databases, so we retain independent clusters rather than coupling worktree lifecycles to one shared server. `file_copy_method = clone` is not enabled globally: it requires filesystem support and is not useful for our current initialization path.

See [worktree verification](docs/devenv-worktrees.md) for the simultaneous-server checks.

## Documentation

- [Initiative scope and capability map](SPEC.md): objectives, scope, and shared boundaries.
- [Backend contract](SPEC-audiobook-backend.md), [web library](SPEC-web-library.md), and [extension submission](SPEC-extension-import.md): requirements and acceptance criteria.
- [Extraction spec](extension/SPEC.md): source-page workflow and safeguards.
- [Architecture](docs/system-design.md): responsibilities and design rationale.
- [Extraction verification](extension/docs/verification.md): recorded checks and remaining gaps.
- [`scripts/install-agent-skills/`](scripts/install-agent-skills/README.md): utility for installing the agent-skills commands, agents, and skills.
- [Yoto developer docs](docs/vendor/yoto/): vendored snapshot of yoto.dev guides, `openapi.json` spec, and GitHub context; refresh via `docs/vendor/yoto/refresh.sh`.
