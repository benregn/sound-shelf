# Implementation Plan: Preserve toml2pi Skill Bundles

## Overview

Extend `scripts/toml2pi` to emit the upstream `skills/` tree and shared `references/` tree together, preserving relative paths such as `../../references/definition-of-done.md`. Pi can then discover each nested `SKILL.md` through its native skill loader; no custom extension is needed.

## Architecture Decisions

- Preserve the source layout beneath a dedicated output root: `<skills-bundle-dir>/skills/...` and `<skills-bundle-dir>/references/...`.
- Add a third CLI argument for the bundle root, preserving the current first two argument positions (`prompts-dir`, `agents-dir`). Default to `.agents/skills/agent-skills`; global use can pass `~/.agents/skills/agent-skills` explicitly.
- Copy the complete `skills/` and `references/` directories, including supporting scripts/assets and per-skill references.
- Refresh only the generated `skills/` and `references/` subdirectories, removing stale upstream files without deleting unrelated bundle-root content.
- Keep these as ordinary files and let Pi’s native recursive skill discovery load them.

## Task List

### Phase 1: Prove bundle behavior
- [x] Task 1: Add offline tests for nested output layout, reference resolution, and refresh behavior.
- [ ] Task 2: Implement configurable skill bundle output in `toml2pi.mjs`.

### Checkpoint: Bundle output
- [ ] Tests pass without network access.
- [ ] Existing prompt and agent output remains unchanged.

### Phase 2: Usage documentation
- [ ] Task 3: Document the new output, third argument, global invocation, and Pi `/reload` step.

### Checkpoint: Complete
- [ ] Focused tests pass and documented usage matches the implemented CLI.

## Task Details

### Task 1: Add offline bundle tests

**Description:** Establish a small test seam around bundle copying and add temporary-fixture tests for the intended layout and refresh semantics. Avoid invoking the script’s network clone in tests.

**Acceptance criteria:**
- [x] Tests assert nested skill and shared reference files land at expected paths, and a `../../references/...` path resolves from a skill directory.
- [x] A repeated conversion removes stale files only from the generated `skills/` and `references/` subtrees while preserving unrelated bundle-root content.
- [x] Tests are offline and fail before the feature is implemented.

**Verification:** Run the focused Node test command from `scripts/toml2pi/`.

**Dependencies:** None.

**Files likely touched:** `scripts/toml2pi/toml2pi.mjs`, test file(s), and possibly `scripts/toml2pi/package.json`.

**Estimated scope:** Medium.

### Task 2: Implement configurable skill bundle output

**Description:** Add the third optional CLI argument for the skills bundle root, defaulting to `../../.agents/skills/agent-skills`. Copy the source repository’s complete `skills/` and `references/` trees beneath it while preserving existing prompt and agent argument behavior.

**Acceptance criteria:**
- [ ] Output has `<bundle>/skills/<skill-name>/SKILL.md` and `<bundle>/references/...` with upstream relative paths intact.
- [ ] Existing prompt and pi-subagents agent generation is unchanged.
- [ ] Refresh replaces only the generated subtrees and removes stale upstream files.

**Verification:** Run offline tests, then run the converter against its source checkout and inspect generated paths and a representative shared-reference link.

**Dependencies:** Task 1.

**Files likely touched:** `scripts/toml2pi/toml2pi.mjs`.

**Estimated scope:** Medium.

### Task 3: Document usage

**Description:** Update the README to explain the generated nested skill bundle, default project output, optional third argument, and a global invocation targeting `~/.agents/skills/agent-skills`.

**Acceptance criteria:**
- [ ] Existing invocations remain valid and documented.
- [ ] Global example preserves the bundle root expected by `../../references/...` links.
- [ ] README notes that Pi discovers skills natively and `/reload` refreshes discovery.

**Verification:** Check examples against the implemented CLI and inspect Markdown paths manually.

**Dependencies:** Tasks 1–2.

**Files likely touched:** `scripts/toml2pi/README.md`.

**Estimated scope:** Small.

## Risks and Mitigations

| Risk | Impact | Mitigation |
|---|---|---|
| Flat output or copying only `SKILL.md` breaks relative references and bundled assets. | High | Preserve both source trees and test the nested paths. |
| Repeated conversion leaves removed upstream files behind. | Medium | Replace only the generated `skills/` and `references/` subdirectories. |
| Some source instructions may use repo-root-relative commands that assume a particular working directory. | Medium | Keep this change focused on preserving resources; track command portability separately rather than silently rewriting source content. |
