# Tasks: verified private AAC/M4A candidate

Status: **A1–A4 complete and independently approved. Final stacked task-document cleanup pending; operator handoff/merge review remains pending.** Design/defaults/security/overlaps: [plan.md](plan.md). All paths below are relative to this worktree.

## Before implementation

- [x] Operator approves `prepare_upload/3`, native AAC-LC 64k mono / 128k stereo and the proposed AAC framing allowance; authorizes implementation through fresh Devin SWE agents and Pi gpt-6.1-sol:medium reviewers in Herdr (operator subsequently specified `--permission-mode dangerous` for future implementation tasks; the existing A1 agent was launched smart), frequent commits/pushes and one stacked branch per task. Required review findings must be fixed before advancing. No merge is authorized.
- [x] Refresh worktree status, applicable instructions and current callers. Confirm FFmpeg/FFprobe capabilities, available existing dependencies and an unused `MIX_TEST_PARTITION`; report blockers without installing dependencies, changing gates or borrowing another worktree's build/storage/database state.
- [x] Record the implementation baseline with the commands below. No baseline tests or demo were run for planning. Write failing focused tests before each behavior change; keep MP3 verification gates intact.

## Current orchestration state

- Plan committed/pushed as `4b1bf6d`, PR [#19](https://github.com/benregn/sound-shelf/pull/19). A1 reviewed/committed/pushed as `572ce06`, PR [#20](https://github.com/benregn/sound-shelf/pull/20), in GitHub stack #21.
- A2 reviewed/pushed `8c9dc3a`, PR [#24](https://github.com/benregn/sound-shelf/pull/24); A3 reviewed/pushed `02819c3`, PR [#25](https://github.com/benregn/sound-shelf/pull/25). A4 reviewed/pushed as `8633b29`, PR [#26](https://github.com/benregn/sound-shelf/pull/26). Its unpublished branch was renamed through `gh stack modify` to `aac-a4-verification-evidence` because the remote already has `docs`; no existing remote branch changed. SSH push outcome was confirmed via API; stack submission used authenticated HTTPS with per-command config only. Fresh A4 implementation agent `aac_a4_impl`, pane `wG:p1M`, session `glistening-kookaburra`, launched with `--model swe --permission-mode dangerous`. Previous A1–A3 panes closed after approval. A2 watch `a7b74b50` handled through cursor **258**; despite the requested dangerous mode, Devin surfaced an approval dialog for deleting its generated `/tmp/aacprobe/enc_err.txt`. That state was not task completion. Operator approved this cleanup and future cleanups of this task's own generated temporary files; the dialog was approved and A2 resumed. This does not authorize broader filesystem deletion. Later cursor **263** was also an interim thinking/tool state, not completion; A2's final result watch `1f9cc557` consumed marker `AAC_A2_IMPL_DONE_13f0` at cursor **289**: author reports common AAC success, source retention, all-pass arguments and full `mix ci`143 tests green (focused87). Independent review `aac_a2_review` requested a correction: 12-second inputs are not AAC-frame-aligned, and identical 12.1-second progress reports do not prove independent sample-count equality. No code blockers; focused87, compile/format and a killed MOV-drefs mutation passed independently. Watch `b9b532be` consumed final marker `AAC_A2_REVIEW_DONE_87bd` at cursor296; complete report retrieved at cursor299 in `/tmp/aac-a2-review-87bd.md`. Author corrected the wording and stale Prepared moduledoc, then compile/format/diff passed. Reviewer reapproved A2 at cursor **303**; no remaining blockers. Library supervisor confirmed the narrow A4 README pointer hunk does not conflict with completed L5.
- Initial baseline compile failed because this worktree had no backend dependencies. Operator subsequently approved fetching existing locked dependencies and the read-only `psql -lqt` check. `mix deps.get` completed with no lockfile changes; the ignored Quokka dependency repository needed local Git reftable storage for case-colliding upstream refs. No package upgrades or shared-worktree changes. Fetch reported the pre-existing Bandit 1.14.0 advisory EEF-CVE-2026-116078 (HTTP/2 one-byte DATA-frame memory amplification); no server is exposed by these media tests and remediation is outside this no-upgrade milestone.
- Devin's approved read-only check confirmed `aacm4acandidate` was unused. All subsequent test/CI commands use that partition. FFmpeg/FFprobe 8.1.1 and Elixir 1.20.4 are present.
- Watch `4b56a33c` handled through agent state-change cursor **236** (permission dialog, not completion). Watch `cdbb0b70` handled through cursor **248**: A1 implementation complete, awaiting review.
- A3 result watch `be126a2c` consumed marker `AAC_A3_IMPL_DONE_c68a` at cursor **307**. Author reports tests-only changes (three files), media.ex unchanged; final full CI159, focused media/probe69, compile/format/assets/quality checks passed. Independent PCM accounting: 529,408 samples at44.1k and96,256 at8k, equal source/candidate in these fixtures; loudnorm progress reports rounded upward within0.1s. Fresh reviewer `aac_a3_review` APPROVED: independent focused103, compile/format/diff passed; wrong-tags metadata-gate mutation caught and exact bytes restored. No blockers. Optional wording corrected (8k is a low rate, not the lowest;7350 supported). Watch `b9d3d6bb` consumed marker at cursor312; full report retrieved at cursor315 (`/tmp/aac-a3-review-39f2.md`); author correction completed at317. Timing remains fixture-specific; no new production correction/tolerance change claimed.
- A4 watch `c9cf58d6` consumed marker `AAC_A4_IMPL_DONE_a19e` at cursor **321**: documentation-only changes to local-media.md/README; final focused103/fullCI159/compile/assets passed. Fresh `aac_a4_review` independently reproduced PCM counts/low-rate measurements and required only replacing unsupported failure-case byte-equality wording with source-retention wording. Watch `d6ff06e5` consumed final marker at326; full report retrieved at329 (`/tmp/aac-a4-review-ee27.md`). Author fixed it at331; reviewer APPROVED A4 at333 with no remaining blockers. Low-rate25k is an observed average, not a cap; timing statements are fixture-scoped; no playback/real-import claim.
- Baseline: storage 33/33 and full `mix ci` 140/140 passed. A1 red run produced two expected filename mismatches; green storage 34/34, compile/format/strict Credo/zero-clone checks passed. Source changes are limited to `storage.ex` and `storage_test.exs`. Fresh Pi reviewer `aac_a1_review` approved with no findings: independent storage 34/34, compile, format and diff checks passed; a temporary MP3-only cleanup mutation failed the M4A regression as intended and exact bytes were restored. Review watch `c55adcbf` handled through cursor **253**.

## A1 — Own the M4A candidate filename through allocation and cleanup

**Description:** Extend existing attempt naming from fixed MP3 to the fixed same-format filename derived from the ownership-validated staged reference. No selectable output path or new storage API.

**Acceptance criteria:**

- [x] Owned `.upload.m4a` allocates an absent `candidate.m4a` beneath a newly generated 0700 attempt; MP3 still allocates `candidate.mp3`. Separate allocations never adopt/overwrite an existing candidate. Returned candidate reference stays relative.
- [x] Cleanup derives only that reservation's fixed candidate name, rechecks existing root/marker/attempt ownership, and removes only the owned regular candidate and empty attempt directory. Forged/traversing references or a symlink cannot delete an outside sentinel; unexpected files/other attempts remain untouched. Do not duplicate the whole existing ownership failure matrix for AAC.
- [x] Focused AAC allocation/cleanup tests prove staged source and sibling bytes remain unchanged; existing MP3 storage tests still pass. No upload allowlist, schema, marker version or staging semantics change.

**Primary files (2):**
- `backend/lib/sound_shelf/storage.ex`
- `backend/test/sound_shelf/storage_test.exs`

**Dependencies:** Approval/baseline only. **Scope:** Small foundation.

**Verification:** `mix test test/sound_shelf/storage_test.exs` and `mix compile --warnings-as-errors`; inspect allocation, absent-path check and discard together for any remaining hardcoded MP3 basename.

## A2 — Prepare and verify ordinary mono/stereo AAC through the shared path

**Description:** First complete audio slice: owned staged AAC/M4A → normalized private verified M4A, using the same orchestration as MP3.

**Acceptance criteria:**

- [x] Rename the entry point to `Media.prepare_upload/3` and update current callers, including MP3 tests/docs. Replace the obsolete AAC-unsupported test with real common AAC success. Use small codec-specific argument/rate clauses, not duplicate preparation or a registry. `%Prepared{}`, exact title/author input semantics and safe errors stay unchanged; invalid pairs/rates/channels are rejected.
- [x] Measurable generated mono 44.1 kHz and stereo 48 kHz AAC sources produce private owned M4A candidates using native AAC-LC at requested 64k/128k, one lossy output encode and no lossy intermediate. Verify AAC/approved MPEG-4 container, unchanged rate/channels, entered title/artist over source tags, complete strict decode, plausible decoded duration, -16 ±1 LUFS and peak ≤ -1 dBTP. Both staged sources remain byte-identical. Add the source-versus-candidate rate/channel check to shared verification without weakening MP3 assertions.
- [x] Captured real invocations prove measurement → encode → verification, explicit rate/channels and overwrite refusal. **Every MOV input** has file-only protocols, forced MOV demuxer and disabled drefs/absolute aliases before `-i`; both source/candidate probe passes keep their existing restrictions. Existing deadlines/output limits/cleanup behavior remain. Independent assertions use restricted probe/decode arguments too. Document the new API and its private-only boundary without claiming AAC evidence before tests run.

**Primary files (4):**
- `backend/lib/sound_shelf/media.ex`
- `backend/test/sound_shelf/media/master_test.exs`
- `backend/test/support/media_fixtures.ex`
- `backend/docs/local-media.md`

**Dependencies:** A1. **Scope:** Medium; two fixed encoder choices inside the existing path.

**Verification:** `mix test test/sound_shelf/media/master_test.exs test/sound_shelf/media/probe_test.exs test/sound_shelf/storage_test.exs`; `mix compile --warnings-as-errors`. Retain all unrelated MP3 success/failure/isolation cases, changing only the API name and superseded AAC-rejection expectation.

## Checkpoint — Ordinary path before more cases

- [x] A1/A2 focused checks pass; actual common AAC observations and invocation count are recorded, not inferred from MP3 evidence.
- [x] Review confirms one shared orchestration, private candidate/source retention, unchanged upload allowlist, all-pass isolation and no library/lifecycle/config/dependency work. If common audio cannot meet the policy, stop before growing the design.

## A3 — Pin down AAC framing, a few failures and input isolation

**Description:** Verify the AAC-specific risks using existing real-media helpers/wrapper patterns, not a new test harness or exhaustive matrix.

**Acceptance criteria:**

- [x] Non-frame-aligned and low-rate (e.g. 8 kHz) AAC fixtures exercise priming/edit-list/end padding. Compare decoded-duration observations with independent decoded-sample accounting; use the plan's bounded AAC formula, not exact equality or container duration. A substantially shortened but decodable candidate fails duration verification; wrong tags, corruption and candidate rate/channel mismatch hit their intended gates. Make a local duration correction only if demonstrated necessary; do not loosen thresholds without evidence/approval.
- [x] Silent AAC and a failed/timed-out encode return safe failures. Source/sibling bytes survive, failed owned candidates are removed, and an unexpected leftover preserves the primary error. Reuse existing shared MP3/runner tests for other measurement/output-limit/peak/loudness/cleanup faults rather than reproducing the entire catalogue.
- [x] Real external-reference M4A inputs cannot reach a test-owned FIFO at measurement, encode or candidate verification; substitute after valid staging/probing to reach each pass and include an effective positive control. A disguised playlist cannot contact a test-owned ephemeral loopback listener. Retain existing probe isolation/mismatched-pair tests; add a raw ADTS AAC renamed `.m4a` rejection if missing. Capture/assert restrictions on both FFprobe invocations as well as all three FFmpeg passes. No real remote/private endpoint is contacted.

**Primary files (at most 4):**
- `backend/test/sound_shelf/media/master_test.exs`
- `backend/test/support/media_fixtures.ex`
- `backend/test/sound_shelf/media/probe_test.exs`
- `backend/lib/sound_shelf/media.ex` — only fixture-proven local verification/argument corrections

**Dependencies:** A2/checkpoint. **Scope:** Medium; keep the new fixtures/cases focused, sharing the current wrappers rather than adding an abstraction.

**Verification:** `mix test test/sound_shelf/media/master_test.exs test/sound_shelf/media/probe_test.exs test/sound_shelf/storage_test.exs`; `mix compile --warnings-as-errors`. Positive controls must demonstrate the hostile fixture actually reaches its sentinel/listener when deliberately unrestricted, and protected passes must fail without sentinel access (not merely time out).

## A4 — Record bounded evidence and run existing full gates

**Description:** Finish the narrow documentation/handoff after actual media checks. Do not add a demo endpoint or publication step.

**Acceptance criteria:**

- [x] Update local-media.md with API, encoder/rate/layout defaults, AAC tolerance rationale, actual tool versions and generated-media measurements: codec/container, duration, tags, loudness/peak, one encode, privacy/source retention and selected failure/isolation results. Distinguish proposed from measured values. Preserve MP3 evidence and runner limitations; identify any missing representative-recording/playback evidence explicitly.
- [x] Coordinate the small `backend/README.md` media pointer hunk with library L5's planned usage section. No config/assets/dependencies, library resources/routes/components/tests or original/other-worktree files change. No HLS, metadata-preservation, readiness/download or end-to-end claim is made.
- [x] Focused103 and fullCI159, compile/assets, format/strict Credo/zero-clone/Reach pass with no suppressed/skipped tests or lowered thresholds. Recorded outcomes and baseline setup/advisory above. Independent A4 review approved after wording fix. Commits/pushes are operator-authorized; operator handoff review is still required before any later merge/next feature.

**Primary files (2, plus task-result notes here):**
- `backend/docs/local-media.md`
- `backend/README.md`

**Dependencies:** A3; coordinate README integration with the library session, but no library-code dependency. **Scope:** Small documentation/verification finish.

**Verification:** Run the focused suite and full commands below; self-review final diff for scope, security flags on every input pass, duplicated preparation, source loss and unsupported claims.

## Final stacked cleanup — after A4 approval

- [ ] On a new stacked branch, remove only `tasks/plan.md` and `tasks/todo.md`, as requested by the operator. Keep completed status/evidence in the preceding A4 commit and persistent media docs/PR descriptions.
- [ ] Use a fresh Devin SWE/dangerous implementation agent and fresh Pi medium reviewer for the two-file cleanup. Review the exact deletion-only diff before commit/push; no runtime changes or unnecessary test reruns. No merge is authorized.

## Existing repository commands — for later authorized implementation only

Run from this worktree's `backend/`, with existing dependencies, pinned tools, FFmpeg/FFprobe and Postgres available:

```sh
# Confirm this suffix is unused by other sessions first.
export MIX_TEST_PARTITION=aacm4acandidate
ffmpeg -version
ffprobe -version

# Focused media/storage checks:
mix test test/sound_shelf/storage_test.exs
mix test test/sound_shelf/media/master_test.exs test/sound_shelf/media/probe_test.exs test/sound_shelf/storage_test.exs

# Full backend gates from README/mix.exs:
mix compile --warnings-as-errors
mix assets.build
mix ci
```

`mix test` invokes `ash.setup --quiet`, even for filesystem/media tests; the partition makes its database `sound_shelf_testaacm4acandidate`. `mix ci` includes warnings-as-errors, format checking, tests, strict Credo, zero-clone ex_dna and Reach architecture/smell checks. Do not use `mix setup`, database reset/drop, `mix precommit` (format/unlock side effects) or dependency installation as validation shortcuts. Missing prerequisites are blockers, not permission to install/change shared state.

No application server is required: test endpoint `server: false` means no normal listening-port requirement; hostile-input tests use existing test-owned port-0 listeners. If a later separately approved manual server is needed, use an independent database/storage root and confirm a free `PORT`; do not reuse library/default dev state or invent runtime infrastructure. Extension files are untouched, so extension checks are not required for this milestone.

## Planning self-check

- [x] New sibling worktree/branch from committed HEAD; both targets absent before drafting; no original/library changes copied or modified.
- [x] Required specs/instructions/code/tests/fixtures inspected; defaults distinguished from historical MP3 and unobserved AAC evidence.
- [x] Four ordered tasks, each with explicit dependencies, testable criteria, verification and at most five primary files; checkpoint and final review included.
- [x] Scope and concrete README/config/library overlaps documented; independent test database/port needs identified without new infrastructure.
- [x] Both documents checked for consistency, relative links and file hygiene. Planning performed no implementation, tests/demo, install, application/database mutation, commit, merge or delegation.
- [x] Implementation/orchestration approval received. All implementation tasks/checks remain pending.
