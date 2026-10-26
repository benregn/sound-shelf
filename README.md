# SoundShelf

A personal audio project with a Chrome extraction extension and an Elixir/Phoenix/Ash backend. The extension captures helsbib.dk audiobook URLs and metadata and copies the URL; it does not download audio. The backend currently has an upload-only resource and guarded lifecycle actions, not a complete acquisition/preparation workflow.

The approved [audiobook initiative](SPEC.md) specifies durable HLS/upload imports, a web library, and explicit extension submission. Approval does not mean these capabilities are implemented or verified.

## Development

The [extension](extension/README.md#tooling-and-commands) and [backend](backend/README.md#local-setup) READMEs are the canonical procedures; the quick starts below cover the common path.

Install [mise](https://mise.jdx.dev/), then install the pinned repository tools:

```sh
mise install
```

For the extension, from the repository root:

```sh
cd extension
pnpm install
pnpm exec lefthook install  # Install the repository Git hooks
pnpm dev
```

Checks/build, from `extension/`:

```sh
pnpm check
pnpm exec vitest run
pnpm build
```

Load `extension/.output/chrome-mv3` unpacked in Chrome and reload the helsbib.dk page after installation/update. The [extension README](extension/README.md) covers installation, toolbar use, and debugging.

For the backend, have local Postgres running with the development credentials configured in `backend/config/dev.exs`, then run from the repository root:

```sh
cd backend
mix setup       # Installs dependencies/assets and initializes the local database
mix phx.server
```

Visit `http://localhost:4000` (default port). Setup changes the database; it is not a read-only check. The [backend README](backend/README.md) covers database prerequisites, checks, media tools, and current limitations.

## Documentation and repository ownership

- [Initiative scope and capability map](SPEC.md): approved behavior, shared boundaries, and outstanding implementation work.
- [Backend contract](SPEC-audiobook-backend.md), [web library](SPEC-web-library.md), and [extension submission](SPEC-extension-import.md): requirements and acceptance criteria.
- [Extraction spec](extension/SPEC.md): existing source-page workflow and safeguards.
- [Architecture](docs/system-design.md): responsibilities, rationale, future models, and later deployment/backup decisions.
- [Extraction verification](extension/docs/verification.md): dated historical evidence and remaining browser checks, not fresh runtime verification.
- [`extension/`](extension/README.md) and [`backend/`](backend/README.md): implementation status, component setup/use, and canonical check procedures; each owns its dependencies and build commands. Root Git, Mise, editor settings, Chrome DevTools MCP, and Lefthook configuration stay shared.
- [`scripts/toml2pi/`](scripts/toml2pi/README.md): developer utility for regenerating agent templates; separate from application setup.

Current versions/settings and internal interfaces live in code, configuration, and lockfiles. Applicable `AGENTS.md` files contain working rules. Generated output, reusable skills/prompts, and git-ignored `scratch/` are not project requirement documents.
