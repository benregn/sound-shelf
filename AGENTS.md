# Audio tools monorepo

This is a personal project with no public distribution or backwards compatibility requirement.

## Working boundaries

- `extension/`: TypeScript/WXT/Svelte Chrome extension using pnpm. Read `extension/AGENTS.md` before changing it.
- `backend/`: Elixir/Phoenix/Ash application. Read `backend/AGENTS.md` before changing it.
- [Initiative spec](SPEC.md): scope, capability map, and shared safeguards. Consult the relevant linked capability spec when the task requires it; [extraction requirements](extension/SPEC.md) remain separate.
- [System design](docs/system-design.md): architecture decisions and rationale, including later deployment/backup requirements.
- `scratch/`: git-ignored working files. Ignore when searching.

Keep the backend architecture: Phoenix for web/API, Ash for persistent resources/actions, Postgres for records, Oban for durable jobs, and local disk for files. Elixir coordinates external FFmpeg conversion/normalization. These are required choices, not a claim that all capabilities exist.

Mise owns repository tool versions; each project owns its dependencies and build commands. Keep extension dependencies and build configuration inside `extension/`. Generated extension files are in `extension/.wxt/` and `extension/.output/`.

## Extension checks

Run pnpm commands from `extension/`, or use `pnpm --dir extension` from the root. Verification commands, run from `extension/`:

```sh
pnpm check
pnpm exec vitest run
pnpm build
```

[Extension](extension/README.md) and [backend](backend/README.md) READMEs own setup and development procedures. Requirements and historical verification records are not evidence of fresh runtime verification.
