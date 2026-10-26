# SoundShelf

A personal audio project containing the Bib Grabber Chrome extension and an Elixir/Phoenix/Ash backend under development for audiobook import and preparation. Yoto playlist delivery is future scope.

## Start here

- [Extension setup, installation, and use](extension/README.md): capture and copy an audiobook stream URL from helsbib.dk.
- [Backend setup and development](backend/README.md): run the existing Phoenix application locally. The complete import workflow is not yet implemented.
- [Product scope and success criteria](docs/product-descriptions.md): what should be built and why.
- [System design decisions](docs/system-design.md): agreed policies for processing, storage, deployment, access, and recovery.
- [Program design](docs/program-design.md): backend responsibility boundaries and implementation guarantees.
- Verification and remaining work: [extension](extension/docs/verification.md), [backend](backend/docs/verification.md). Requirements and design approval do not establish successful implementation.
- [toml2pi](scripts/toml2pi/README.md): optional prompt-conversion utility, separate from application development.

## Extension development

Install [mise](https://mise.jdx.dev/), then from the repository root:

```sh
mise install
cd extension
pnpm install
pnpm exec lefthook install
pnpm check
pnpm exec vitest run
pnpm build
```

`mise.toml` owns tool versions. `pnpm exec lefthook install` enables the repository's Git hooks; their definitions are in `lefthook.yml`.

Run `pnpm dev` from `extension/` for development. Load `extension/.output/chrome-mv3` as an unpacked Chrome extension after building; reload the helsbib.dk page after installation or updates. See the [extension README](extension/README.md) for the full procedure and usage limits.

## Repository layout

`extension/` and `backend/` own their dependencies, tests, and build commands. Shared product and design documentation lives in `docs/`. Git, Mise, editor, Chrome DevTools MCP, and Lefthook configuration live at the root. `scratch/` is ignored working material, not authoritative documentation.
