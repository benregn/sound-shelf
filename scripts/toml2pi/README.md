# toml2pi

Converts [addyosmani/agent-skills](https://github.com/addyosmani/agent-skills) `commands/*.toml` and `agents/*.md` files into [Pi prompt templates](https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/prompt-templates.md) — a built-in Pi feature where Markdown files in a prompt directory become `/` slash commands.

## Usage

Requires Git, network access to the source repository, and the Node/pnpm tools managed by the root `mise.toml`. From the repository root:

```sh
mise install
cd scripts/toml2pi
pnpm install
pnpm convert                              # default output (see below)
# Alternatively, choose output directories:
# node toml2pi.mjs [prompts-dir] [agents-dir]
```

Conversion overwrites same-named output files. It also hard-resets an existing `/tmp/agent-skills` clone to `origin/main`; do not keep unrelated work there. Review generated diffs before committing.

Run `/reload` in an active Pi session (or restart Pi) after converting to pick up the new commands.

## What it does

1. Shallow-clones the agent-skills repo into `/tmp/agent-skills`. If a clone already exists, it fetches and hard-resets to `origin/main` instead. The clone is disposable — delete it for a fresh clone.
2. For each `commands/*.toml`, writes `<command>.md` into the prompts dir:
   - `description` → `description:` frontmatter (the built-in loader shows this in command completion; it falls back to the first body line if missing)
   - `model` → `model:` frontmatter, if the source ever adds one (see Caveats)
   - `prompt` → the template body, passed through untouched. Built-in Pi natively supports both `$ARGUMENTS` and `$@` plus `$1..$N`, `${1:-default}`, `${@:N}` — so no placeholder rewriting is needed.
3. For each `agents/*.md` (Claude Code subagent definition: `name`/`description` frontmatter + system prompt), writes:
   - a prompt template `<agent>.md` into the prompts dir with `subagent: true` frontmatter, and
   - a pi-subagents agent definition `<agent>.md` into the agents dir, with `inheritProjectContext: true` so children see the repo's `AGENTS.md` (Claude Code subagents get the project `CLAUDE.md` the same way).

## Output

Defaults (relative to this directory, i.e. the project root's `.pi/`):

- `../../.pi/prompts/` — project-local prompt templates (loaded after project trust is granted)
- `../../.pi/agents/` — pi-subagents definitions

For global commands, pass `~/.pi/agent/prompts` as the first argument.

The source repository determines the generated names. The [converter](toml2pi.mjs) owns the transformation; inspect `.pi/prompts/` and `.pi/agents/` for current output rather than maintaining a separate inventory here.

## Caveats

- **Only `description` and `argument-hint` are built-in frontmatter keys.** Built-in Pi ignores everything else. The `model:` key and the agents' `subagent: true` key only take effect with the [pi-prompt-template-model](https://github.com/nicobailon/pi-prompt-template-model) extension installed; without it, those templates simply run inline. The `.pi/agents/` definitions need the pi-subagents extension.
- Several source prompts reference skills from the repo's `skills/` directory (e.g. "spec-driven-development") that this script does not copy. The commands still work as plain prompts, but their skill-referenced behavior degrades to the prompt text alone.
- Conventional prompt directories only load direct `.md` children; the output flat-map assumes command/agent file names don't collide.