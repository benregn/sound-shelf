# Audio tools monorepo

This is a personal project with no public distribution or backwards compatibility requirement.

## Structure

- `extension/`: existing TypeScript/WXT/Svelte Chrome extension. Read `extension/AGENTS.md` before changing it.
- `docs/`: shared project structure and product descriptions.
- `backend/`: Elixir/Phoenix/Ash application.
- `scratch/`: git ignored directory for various scratch files. Ignore when searching.

## Technology and tooling

- The extension retains TypeScript, WXT, Svelte, and pnpm.
- The backend uses Elixir, Phoenix, and Ash. Phoenix provides the web interface and API. Ash models persistent resources and application actions.
- Oban is the durable job system.
- Postgres is the database.
- Files are stored on local disk.
- FFmpeg runs as an external process for audio conversion and normalization. Elixir coordinates execution and tracks results.
- Mise manages tool versions and can provide repository-level development and check tasks. Each project retains its own dependency files and build commands.

Run pnpm commands from `extension/`, or use `pnpm --dir extension` from the root.

Extension verification commands, run from `extension/`:

```sh
pnpm check
pnpm exec vitest run
pnpm build
```

Generated extension files are in `extension/.wxt/` and `extension/.output/`. Keep extension dependencies and build configuration inside `extension/`.
