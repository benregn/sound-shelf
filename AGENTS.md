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

Mise owns repository tool versions; each project owns its dependencies and build commands. Keep extension dependencies and build configuration inside `extension/`. Generated extension files are in `extension/.wxt/` and `extension/.output/`.

## Extension checks

Run pnpm commands from `extension/`, or use `pnpm --dir extension` from the root. The canonical [extension check procedure](extension/README.md#tooling-and-commands) includes these commands, run from `extension/`:

```sh
pnpm check
pnpm exec vitest run
pnpm build
```

Use the [backend README](backend/README.md#checks-and-media-prerequisites) for backend checks. Follow the component READMEs for full procedures and prerequisites.

## Devbox workspace

- On the exe.dev devbox, the persistent checkout is `/home/exedev/workspace/sound-shelf`.
- Read [the devbox guide](docs/devbox.md) for installed tools, local services,
  private media paths, and service management. These machine-specific settings
  are not production deployment defaults.
- Use the versions in `mise.toml`; `mise exec -- COMMAND` also works in
  noninteractive shells. Do not upgrade dependencies or rewrite lockfiles as
  part of environment setup.
- Mise installs FFmpeg/FFprobe and PostgreSQL binaries, not a running database.
  Reuse an existing local server; follow `backend/README.md` to initialize a
  new local cluster only when needed. Never overwrite an existing cluster.
- Backend setup/build/run: from `backend/`, run `mix setup`,
  `mix compile --warnings-as-errors`, `mix assets.build`, and `mix phx.server`.
  PostgreSQL and FFmpeg/FFprobe must be available. Run `mix ci` for the full
  quality gate, or `mix test` for ExUnit and
  `node --test test/js/*_test.mjs` for the JavaScript hooks.
- Extension setup: from `extension/`, run `pnpm install --frozen-lockfile`,
  then the checks above. Install repository hooks with
  `pnpm exec lefthook install`.
- Keep database files, media, credentials, generated files, and dependency
  caches out of Git. Never point tests at the development media root.
- GitHub access on this VM uses the attached integration's HTTPS remote,
  without a personal access token on disk. Push environment changes on a
  topic branch; do not force-push or change unrelated application code.
