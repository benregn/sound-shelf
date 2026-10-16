# Audio tools

A personal audio project containing a Chrome extension and a planned Elixir/Phoenix/Ash backend for audio processing and Yoto playlist management.

## Repository structure

- [`extension/`](extension/README.md) contains the Bib Grabber Chrome extension, its package files, tests, and extension-specific documentation.
- [`docs/`](docs/) contains the shared [project structure](docs/project-structure.md) and [product descriptions](docs/product-descriptions.md).
- `backend/` is planned and has not been created.

Git, Mise tool versions, editor settings, Chrome DevTools MCP configuration, and Lefthook configuration stay at the repository root. The extension manages its own dependencies with pnpm.

## Extension development

From the repository root:

```sh
mise install
cd extension
pnpm install
pnpm exec lefthook install
pnpm check
pnpm exec vitest run
pnpm build
```

Run `pnpm dev` from `extension/` for development. The production Chrome extension is built into `extension/.output/chrome-mv3` relative to the repository root. See the [extension README](extension/README.md) for installation and usage.
