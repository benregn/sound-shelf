# Audio tools monorepo

This is a personal project with no public distribution or backwards compatibility requirement.

## Structure

- `extension/`: existing TypeScript/WXT/Svelte Chrome extension. Read `extension/AGENTS.md` before changing it.
- `docs/`: shared project structure and product descriptions.
- `backend/`: planned Elixir/Phoenix/Ash application; not yet created.

## Tooling

Mise tool versions and Lefthook configuration are at the repository root. Run pnpm commands from `extension/`, or use `pnpm --dir extension` from the root.

Extension verification commands, run from `extension/`:

```sh
pnpm check
pnpm exec vitest run
pnpm build
```

Generated extension files are in `extension/.wxt/` and `extension/.output/`. Keep extension dependencies and build configuration inside `extension/`.
