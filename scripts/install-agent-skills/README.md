# install-agent-skills

Converts [addyosmani/agent-skills](https://github.com/addyosmani/agent-skills) `commands/*.toml` and `agents/*.md` files into [Pi prompt templates](https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/prompt-templates.md) — a built-in Pi feature where Markdown files in a prompt directory become `/` slash commands — and copies the source repo's `skills/` tree directly into a skills root so the skills the commands refer to resolve under Pi, inlining each skill's links into the shared `references/` tree so every generated skill is self-contained.

## Usage

Requires Git, network access to the source repository, and the Node/pnpm tools managed by the root `devenv.nix` and `devenv.lock`. From the repository root:

```sh
devenv shell
cd scripts/install-agent-skills
pnpm install
pnpm convert                                   # default output (see below)
# Alternatively, choose output directories:
# node install-agent-skills.mjs [prompts-dir] [agents-dir] [skills-dir]
pnpm test                                      # offline agent and bundle tests
```

Conversion overwrites same-named output files. Each generated skill lands directly in the skills root as `<skills-dir>/<skill-name>/`, alongside any skills installed by other means. A `.install-agent-skills-generated.json` manifest inside the skills root records which top-level dirs the converter owns: on re-run those are replaced (so skills dropped upstream disappear) and everything else — hand-installed skills, notes, other files — is left alone. It also hard-resets an existing `/tmp/agent-skills` clone to `origin/main`; do not keep unrelated work there. Review generated diffs before committing.

Run `/reload` in an active Pi session (or restart Pi) after converting to pick up the new slash commands and skills.

## What it does

1. Shallow-clones the agent-skills repo into `/tmp/agent-skills`. If a clone already exists, it fetches and hard-resets to `origin/main` instead. The clone is disposable — delete it for a fresh clone.
2. For each `commands/*.toml`, writes `<command>.md` into the prompts dir:
   - `description` → `description:` frontmatter (the built-in loader shows this in command completion; it falls back to the first body line if missing)
   - `model` → `model:` frontmatter, if the source ever adds one (see Caveats)
   - `prompt` → the template body, passed through untouched. Built-in Pi natively supports both `$ARGUMENTS` and `$@` plus `$1..$N`, `${1:-default}`, `${@:N}` — so no placeholder rewriting is needed.
3. For each `agents/*.md` (Claude Code subagent definition: `name`/`description` frontmatter + system prompt), writes:
   - a prompt template `<agent>.md` into the prompts dir with `subagent: true` frontmatter, and
   - a pi-subagents agent definition `<agent>.md` into the agents dir, with `inheritProjectContext: true` so children see the repo's `AGENTS.md` and `inheritSkills: true` so they see Pi's discovered skill catalog, including the copied bundle. Skills are available to load on demand, not automatically read into every child prompt.
4. Copies each of the source repo's skills directly into the skills root as `<skills-dir>/<skill-name>/SKILL.md`, including each skill's supporting files and per-skill `references/` subdirectories. Upstream skills link into a shared repo-root `references/` tree via `../../references/...` (or `../../../references/...` from deeper files); for each such link the converter copies the referenced file into that skill's own `references/` dir and rewrites the link to the new relative path, fragment anchors preserved. The shared tree itself is never copied, so every skill is self-contained. Skills that reference the same shared file each get their own copy; a shared file no skill links to is dropped. If a skill already has a same-named file at the destination, the run aborts with a collision error rather than overwriting it. Pi discovers skills recursively and needs no extension: each nested `SKILL.md` is loaded natively.

## Output

Defaults (relative to this directory, i.e. the project root's `.pi/` and `.agents/`):

- `../../.pi/prompts/` — project-local prompt templates (loaded after project trust is granted)
- `../../.pi/agents/` — pi-subagents definitions
- `../../.agents/skills/` — the skills root described above; generated skills sit directly inside it next to the `.install-agent-skills-generated.json` manifest

For global commands, pass `~/.pi/agent/prompts` as the first argument (and `~/.pi/agent/agents` as the second). For a global skills root, pass `~/.agents/skills` as the third argument:

```sh
node install-agent-skills.mjs ~/.pi/agent/prompts ~/.pi/agent/agents ~/.agents/skills
```

The third argument is the directory that will directly contain the generated skill dirs (`<name>/SKILL.md`) — it can be shared with skills installed by other means, since only manifest-listed dirs are replaced. Because shared references are inlined into each skill, a generated skill directory can also be moved or copied elsewhere on its own and its links still resolve.

The source repository determines the generated names. The [converter](install-agent-skills.mjs) owns the transformation; inspect `.pi/prompts/`, `.pi/agents/`, and `.agents/skills/` for current output rather than maintaining a separate inventory here.

## Caveats

- **Only `description` and `argument-hint` are built-in frontmatter keys.** Built-in Pi ignores everything else. The `model:` key and the agents' `subagent: true` key only take effect with the [pi-prompt-template-model](https://github.com/nicobailon/pi-prompt-template-model) extension installed; without it, those templates simply run inline. The `.pi/agents/` definitions need the pi-subagents extension.
- Skill copies are verbatim: some skill bodies use repo-root-relative commands that assume the source repo's working directory. They are not rewritten; if such a command is important, run it from a checkout of [addyosmani/agent-skills](https://github.com/addyosmani/agent-skills) instead.
- Prompt templates only load direct `.md` children, so the command/agent output stays flat and file names must not collide. Skill discovery, by contrast, is recursive — which is why the bundle preserves the nested layout instead of flattening it.