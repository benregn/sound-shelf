# Tasks: toml2pi Skill Bundle

## Phase 1: Prove bundle behavior
- [ ] Task 1: Add offline tests for bundle output in `scripts/toml2pi/`.
  - Acceptance: Test nested skill and shared reference paths, relative-link resolution, stale-file cleanup, unrelated content preservation, and no network dependency.
  - Verification: Focused Node test command; tests fail before feature implementation.
- [ ] Task 2: Implement configurable skill bundle output in `scripts/toml2pi/toml2pi.mjs`.
  - Acceptance: Full `skills/` and `references/` trees copied under a bundle root; current prompt/agent args and output remain compatible; only generated subtrees are refreshed.
  - Verification: Focused tests, then inspect output from a real conversion.

## Checkpoint: Bundle output
- [ ] Offline tests pass.
- [ ] Existing prompt and agent output remains unchanged.
- [ ] `../../references/...` resolves from a generated nested skill.

## Phase 2: Documentation
- [ ] Task 3: Update `scripts/toml2pi/README.md` with the new output, third argument, global invocation, and `/reload` guidance.
  - Acceptance: Examples reflect the argument order and preserve the nested layout.
  - Verification: Check examples against the implementation.

## Checkpoint: Complete
- [ ] Focused tests pass.
- [ ] README matches tested behavior.
