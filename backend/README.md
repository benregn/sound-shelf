# SoundShelf backend

An Elixir/Phoenix/Ash application for the [audiobook import initiative](../SPEC.md).

## Local setup

Prerequisites:

- [mise](https://mise.jdx.dev/) and the repository-pinned Erlang/Elixir tools.
- A running local Postgres service.

From the repository root:

```sh
mise install
cd backend
mix setup
mix phx.server
# Alternatively, an interactive server:
# iex -S mix phx.server
```

`mix setup` installs dependencies, initializes/migrates the database through `ash.setup`, installs/builds assets, and runs seeds. It changes local state; inspect [`mix.exs`](mix.exs) before using it against an existing database.

Visit `http://localhost:4000`.

## Checks and media prerequisites

Run from `backend/`, with Postgres available:

```sh
mix compile --warnings-as-errors
mix assets.build
mix ci
```

`mix ci` runs the full quality gate defined in [`mix.exs`](mix.exs).

Before real-media work, confirm both executables are available:

```sh
ffmpeg -version
ffprobe -version
```
