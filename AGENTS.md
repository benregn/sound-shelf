# Audio tools monorepo

This is a personal project with no public distribution or backwards compatibility requirement.

## Working boundaries

- `extension/`: TypeScript/WXT/Svelte Chrome extension using pnpm. Read `extension/AGENTS.md` before changing it.
- `backend/`: Elixir/Phoenix/Ash application. Read `backend/AGENTS.md` before changing it.
- [Initiative spec](SPEC.md): scope, capability map, and shared safeguards. Consult the relevant linked capability spec when the task requires it; [extraction requirements](extension/SPEC.md) remain separate.
- [System design](docs/system-design.md): architecture decisions and rationale.
- [Yoto developer docs](docs/vendor/yoto/): vendored yoto.dev snapshot (markdown guides + `openapi.json`). Read its `AGENTS.md` before use.
- `scratch/`: git-ignored working files. Ignore when searching.

Phoenix owns the web interface; Ash owns persistent resources/actions and exposes APIs through Ash packages. Use Postgres for records, Oban for durable jobs, and local disk for files. Elixir coordinates external FFmpeg conversion/normalization.

devenv/Nix owns repository tools through `devenv.nix` and `devenv.lock`; run project commands inside `devenv shell` and start project-local Postgres with `devenv up`. Each project owns its dependencies and build commands. Keep extension dependencies and build configuration inside `extension/`. Generated extension files are in `extension/.wxt/` and `extension/.output/`.

## Extension checks

Run pnpm commands from `extension/`, or use `pnpm --dir extension` from the root. The canonical [extension check procedure](extension/README.md#tooling-and-commands) includes these commands, run from `extension/`:

```sh
pnpm check
pnpm exec vitest run
pnpm build
```

Use the [backend README](backend/README.md#checks-and-media-prerequisites) for backend checks. Follow the component READMEs for full procedures and prerequisites.
