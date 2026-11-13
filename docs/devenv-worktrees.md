# Concurrent devenv worktrees

Verified on Apple Silicon macOS with devenv 2.4.0. A temporary detached Git worktree used the same configuration as the primary checkout, but its own dependencies/build output, `.devenv` directory, Postgres cluster and private media paths. No existing database or other worktree was removed or migrated.

## What was tested

Both worktrees ran Postgres 18 and Phoenix simultaneously, while an existing unrelated application already occupied ports 4000 and 4007. Devenv allocated:

- Primary checkout: Postgres 5434, Phoenix 4001, LiveDebugger 4008.
- Temporary checkout: Postgres 5436, Phoenix 4002, LiveDebugger 4009.

Ports are examples from this run, not fixed assignments. Entering each shell after starting its services provided the corresponding `PGPORT`, `PORT` and `LIVE_DEBUGGER_PORT` values. Both `GET /health` endpoints returned HTTP 200 and `{"status":"ok","commit":"unknown"}`.

The same disposable database name was created in both clusters, with different marker rows. Reading back each marker proved that the databases were independent. `SHOW data_directory` matched each worktree's own `PGDATA`. Identically named media probe directories also retained different markers, and both media and upload directories had mode `0700`. Probe databases/files were removed only after verifying their markers.

The first concurrent startup exposed LiveDebugger's independent fixed listener on 4007. The fix allocates that listener separately from Phoenix, keeps it on loopback, and enables its supported fallback port selection. The final simultaneous run passed with both listeners active in both worktrees.

## Reproducing

1. Create a worktree and enter its root. Do not copy `.devenv` or `backend/_build` from another worktree.
2. Run `devenv up --detach`, then `scripts/worktree-setup.sh` (or enter `devenv shell` and run `project-setup`).
3. Run `devenv processes start phoenix`.
4. Repeat in the other worktree. Inspect `devenv processes list` and the URLs printed by Phoenix. Inside each shell, `curl --fail "http://127.0.0.1:$PORT/health"` should succeed.
5. Use separate shell sessions when issuing database commands; the database names are intentionally the same, while `PGPORT` and `PGDATA` differ.
6. Stop services with `devenv processes down` from each worktree before removing a temporary worktree.

## Why not a shared template cluster?

[The Postgres 18 article](https://paagman.dev/postgres-18-database-per-worktree/) clones a large template database inside one cluster with `STRATEGY = FILE_COPY` and `file_copy_method = clone`. That requires a clone-capable filesystem and a template with no connected sessions. It is useful when each worktree needs a large seeded dataset. We currently create empty databases, and independent clusters avoid shared-server lifecycle, permissions and cleanup coupling. We therefore do not enable cloning globally or introduce a shared cluster for this workflow.
