# Audio tools monorepo

This is a personal project with no public distribution or backwards compatibility requirement.

## Working boundaries

- `extension/`: TypeScript/WXT/Svelte Chrome extension using pnpm. Read `extension/AGENTS.md` before changing it.
- `backend/`: Elixir/Phoenix/Ash application. Read `backend/AGENTS.md` before changing it.
- [Shared spec](SPEC.md): product scope and agreed architecture policies. Consult [backend](backend/SPEC.md) or [extension](extension/SPEC.md) specs for component requirements when relevant to the task.
- `scratch/`: git-ignored working files. Ignore when searching.

The backend uses Phoenix for web/API, Ash for persistent resources/actions, Postgres for records, Oban for durable jobs, and local disk for files. Elixir coordinates external FFmpeg conversion/normalization. Keep those architecture choices; rationale and policies live in the shared spec.

Mise owns repository tool versions; each project owns its dependencies and build commands. Keep extension dependencies and build configuration inside `extension/`. Generated extension files are in `extension/.wxt/` and `extension/.output/`.

## Extension checks

Run pnpm commands from `extension/`, or use `pnpm --dir extension` from the root. Verification commands, run from `extension/`:

```sh
pnpm check
pnpm exec vitest run
pnpm build
```

[Extension](extension/README.md) and [backend](backend/README.md) READMEs own setup and development procedures. Requirements and historical verification records are not evidence of fresh runtime verification.
