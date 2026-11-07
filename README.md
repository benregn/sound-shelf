# SoundShelf

A personal audio project with a Chrome extension and an Elixir/Phoenix/Ash backend. The extension extracts helsbib.dk audiobook URLs and metadata without downloading audio.

The [audiobook initiative](SPEC.md) covers durable HLS/upload imports, a web library, and explicit extension submission.

## Development

Install [mise](https://mise.jdx.dev/) and the pinned repository tools:

```sh
mise install
```

Use the [extension README](extension/README.md) for setup, Chrome installation, use, and checks, and the [backend README](backend/README.md) for local setup, checks, and media prerequisites.

Each project owns its dependencies and build commands. Git, Mise, editor, Chrome DevTools MCP, and Lefthook configuration stay at the repository root.

## Documentation

- [Initiative scope and capability map](SPEC.md): objectives, scope, and shared boundaries.
- [Backend contract](SPEC-audiobook-backend.md), [web library](SPEC-web-library.md), and [extension submission](SPEC-extension-import.md): requirements and acceptance criteria.
- [Extraction spec](extension/SPEC.md): source-page workflow and safeguards.
- [Architecture](docs/system-design.md): responsibilities and design rationale.
- [Extraction verification](extension/docs/verification.md): recorded checks and remaining gaps.
- [`scripts/install-agent-skills/`](scripts/install-agent-skills/README.md): utility for installing the agent-skills commands, agents, and skills.
- [Yoto developer docs](docs/vendor/yoto/): vendored snapshot of yoto.dev guides, `openapi.json` spec, and GitHub context; refresh via `docs/vendor/yoto/refresh.sh`.
