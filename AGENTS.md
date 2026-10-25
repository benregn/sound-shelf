# Sound Shelf

Personal, privately hosted software for one user. No public distribution or backwards compatibility requirement; prefer clean forward migrations.

## Projects

- `backend/`: Elixir/Phoenix/Ash, Postgres, Oban, local disk, and external FFmpeg/FFprobe. Business rules go through Ash actions; technical media/storage operations stay separate. Read `backend/AGENTS.md` before backend changes.
- `extension/`: WXT/Svelte/TypeScript Chrome extension using pnpm. Read `extension/AGENTS.md` before extension changes.
- Root `SPEC.md` and module specs describe intended behavior; consult the relevant spec when implementing/changing behavior, not automatically at session startup. `docs/architecture.md` explains ownership and rationale.

## Checks and working files

- Backend checks: `(cd backend && mix ci)`; tests require local Postgres.
- Extension checks from the root: `pnpm --dir extension check`, `pnpm --dir extension exec vitest run`, `pnpm --dir extension build`.
- Keep dependencies/build configuration inside each project. Do not hand-edit generated `extension/.wxt/` or `extension/.output/` files.
- `scratch/` is ignored local working material; exclude it from ordinary searches unless the task concerns its contents.
