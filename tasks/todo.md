# Tasks: Small shared owned-source boundary

Status: Draft; implementation pending approval. Contract/scope: [plan.md](plan.md). Keep the existing modules and media policy; no HLS, jobs, schema or UI work.

## Before implementation

- [ ] Approve the neutral reference, generated source layout and explicit version-2 marker transition; confirm no active version-1 staged sources need a transition.
- [ ] Inspect current branch/worktree and applicable instructions. Do not overwrite unrelated quality/library work or infer permission to commit, merge or delegate.
- [ ] Confirm Postgres and `ffmpeg -version` / `ffprobe -version`; choose an unused `MIX_TEST_PARTITION`.
- [ ] Establish the backend baseline: `mix compile --warnings-as-errors`, `mix assets.build`, `mix ci`. Report baseline/environment blockers without weakening checks.

## S1 — Separate audiobook reservation from source ownership

**Description:** Extract the existing reservation behavior so a book can own a directory before an upload or codec exists. Keep the current upload flow working during this increment.

**Acceptance criteria:**

- [ ] `Storage.reserve_audiobook/2` returns only generated identity/relative directory and creates a version-2 owner marker bound to those values, without a source/extension. Existing sanitization, private permissions, bounded collision handling and sync behavior remain; two identical labels still reserve different directories. Do not rewrite name-allocation logic.
- [ ] Reservation validation no longer requires an upload path. Existing staging/candidate operations still validate their narrow file-reference shapes and run against the new owner marker; codec-independent ownership is not permission to open/delete arbitrary files under a book. Wrong-owner/marker/symlink cases and existing staging regressions remain covered.
- [ ] `discard_reservation/2` removes only an owned marker and otherwise-empty book directory for a known unaccepted reservation. A source, candidate, unexpected file or nested directory causes refusal without being deleted. Version-1 reservations are refused and left untouched; no automatic migration/adoption or broad deletion.

**Verification:**

- [ ] New failing reservation/empty-discard tests, then `mix test test/sound_shelf/storage_test.exs`.
- [ ] `mix compile --warnings-as-errors`.
- [ ] Inspect a test-owned empty reservation/marker, a name collision and a refused nonempty discard; verify original sentinel/source bytes remain unchanged. No actual operator directory is used.

**Dependencies:** Approval/baseline. **Scope:** Small/medium; two primary files.

**Likely files:**

- `backend/lib/sound_shelf/storage.ex`
- `backend/test/sound_shelf/storage_test.exs`

## S2 — Add the owned local-source slot

**Description:** Provide the producer-independent allocation/finish/resolve/targeted-cleanup contract using existing storage/probe helpers. No network fetching or media normalization.

**Acceptance criteria:**

- [ ] Allocate a generated private `.source-<uuidv7>` directory beneath a validated reservation before format is known. A trusted producer can write to fixed `source.mp3` or `source.m4a` without overwriting; `finish_source_attempt/3` accepts only the corresponding trusted format atom, checks ownership/type before hardening, probes the actual allowed pair, syncs, and returns the three-field neutral source reference. Real fixtures prove success without `stage_upload`; absent/invalid/mismatched output never finishes successfully.
- [ ] `resolve_source/2` accepts only the exact generated source-directory/fixed-basename shape, validates reservation/ancestry/private ownership and refuses absolute/traversing/candidate/marker/other-book/symlink references. Reuse existing guards and fixture helpers. Absolute writer paths remain confined to the trusted allocation handle and do not appear in the completed reference or error/log output.
- [ ] Targeted source discard removes only the declared format's known source and an empty source directory, never the book marker or another attempt/candidate. It accepts an allocated attempt handle or its completed reference, checking any supplied format against a completed `source_path`. It can clean a known incomplete output or already-absent source; unknown files/other source basenames are preserved and cause safe refusal. A primary producer error survives failed cleanup; no recursive sweep or new fault framework.

**Verification:**

- [ ] New failing slot/finish/resolve/discard tests, then `mix test test/sound_shelf/storage_test.exs test/sound_shelf/media/probe_test.exs`.
- [ ] `mix compile --warnings-as-errors`.
- [ ] Use existing real MP3/M4A fixtures under `:tmp_dir` as local acquisition stand-ins; inspect neutral results/private modes and unaffected sibling/source/candidate sentinels. This proves only the local handoff, not HLS acquisition.

**Dependencies:** S1. **Scope:** Medium; two primary files. Reuse existing fixture helpers unchanged unless a concrete missing fixture requires a small addition.

**Likely files:**

- `backend/lib/sound_shelf/storage.ex`
- `backend/test/sound_shelf/storage_test.exs`

## Checkpoint A — Storage contract before caller changes

- [ ] Empty reservation and producer-independent MP3/M4A handoff/cleanup work with real files.
- [ ] Existing upload/probe/candidate storage checks still pass; no ownership check became an arbitrary-path permission.
- [ ] Review the small contract before moving callers. No registry, persistent source state, new resource or network mechanism has appeared.

## S3 — Route upload preparation through the shared source

**Description:** Move the current upload producer to the same generated source slots and make media preparation source-neutral. Keep one real preparation implementation and the existing `%Prepared{}` result.

**Acceptance criteria:**

- [ ] `stage_upload/3` now uses reserve → allocate → durable bounded copy → finish and returns `source_path` rather than `upload_path`. Filename validation, exact copy-limit/errors, request/caller independence, failed-stage owned cleanup and source retention remain. Update path-specific test expectations without deleting assertions. Failed staging discards its own source then attempts empty-reservation cleanup; it never touches an accepted/uncertain or unrelated reservation.
- [ ] Rename to `Media.prepare_source/3` / `Storage.resolve_source/2` and update all current callers. Candidate allocation/discard validate the neutral source reference and source-independent owner marker; retain the existing private candidate layout. Candidate cleanup still works after its source file is absent and never deletes source or reservation. Remove obsolete upload-only resolver/discard/reference helpers once callers have moved; no compatibility wrapper, dual preparation implementation or database-field rename.
- [ ] Existing MP3/AAC success, metadata/rate/layout/loudness/duration/decoding, failure/source-retention and all-pass input-isolation tests keep their assertions and pass through the renamed API. Add a focused real preparation case for each format from a source allocated/finished without upload staging; generated local files stand in for acquired output. Success stays a private verified candidate, never readiness/publication.

**Verification:**

- [ ] New source-neutral behavior tests fail before implementation; run `mix test test/sound_shelf/storage_test.exs test/sound_shelf/media/probe_test.exs test/sound_shelf/media/master_test.exs`.
- [ ] `mix compile --warnings-as-errors`.
- [ ] Inspect the complete upload and non-upload source → candidate examples, unchanged source bytes and real FFmpeg invocation restrictions. Confirm all upload-only technical call sites were updated, while persistent resource `upload_path` and its tests remain unchanged.

**Dependencies:** S2/checkpoint A. **Scope:** Medium; four primary files. Most test edits are mechanical API/reference/path updates; if the logical change grows beyond one focused session, split it without exposing two divergent preparation paths.

**Likely files:**

- `backend/lib/sound_shelf/storage.ex`
- `backend/lib/sound_shelf/media.ex`
- `backend/test/sound_shelf/storage_test.exs`
- `backend/test/sound_shelf/media/master_test.exs`

## S4 — Document and verify the parallel handoff

**Description:** Record the actual internal APIs and cleanup responsibilities in local-media docs, then finish the shared prerequisite. No lasting system-design edit or HLS/durable-work implementation.

**Acceptance criteria:**

- [ ] Update local-media examples/reference fields, source/candidate layout and upload/non-upload producer contracts. Describe targeted source deletion versus empty unaccepted-reservation discard, retained-source behavior, no automatic ready/publication step, and version-1 refusal/data preservation. Keep observed MP3/AAC encoder evidence and isolation/runner caveats; do not present old `.upload` layout/examples as current or claim HLS/job verification.
- [ ] Record focused/full checks and concrete outcomes here, with no private media/paths. Coordinate the small README API-pointer edit with any other work; leave specs, `docs/system-design.md`, library resources, schemas, config, dependencies and quality gates untouched.
- [ ] Final self-review confirms the shared boundary can be consumed by durable uploads and later HLS without source-kind branches in preparation. Operator reviews before either separately authorized implementation track starts editing the shared contract.

**Verification:**

- [ ] Run the mixed storage/probe/master suite with `--seed 812347`, then `--seed 764542` to check isolation.
- [ ] `mix compile --warnings-as-errors && mix assets.build && mix ci`.
- [ ] Check docs links/examples, final diff scope, raw-path/log leakage and retained safety assertions. Builds/mocks alone are not the local-source preparation evidence.

**Dependencies:** S3. **Scope:** Small; two primary documentation files plus result notes in this task list.

**Likely files:**

- `backend/docs/local-media.md`
- `backend/README.md` — existing media API pointer only

## Commands and test discipline

All implementation commands run from `backend/` using repository-pinned tools and existing dependencies. Choose an unused database suffix before running commands, for example:

```sh
export MIX_TEST_PARTITION=ownedsource
mix test test/sound_shelf/storage_test.exs test/sound_shelf/media/probe_test.exs test/sound_shelf/media/master_test.exs
mix compile --warnings-as-errors
mix assets.build
mix ci
```

`mix test` invokes `ash.setup`; it affects the selected test database even for media tests. No database reset/drop, global application-env/cwd mutation, dependency/CI changes or unrelated schema-changing tests are added. Preserve async media/storage cases; use ExUnit `:tmp_dir` and existing fixtures/callbacks. No additional runner/FFmpeg policy changes or exhaustive race/failure matrix is required here. Do not use `mix precommit` as validation because it formats/unlocks dependencies.

## Final checkpoint and stop

- [ ] S1–S4 focused/real-media/full checks pass, or genuine baseline/environment blockers are explicitly reported.
- [ ] No source/file request resource, arbitrary-path input, legacy adoption, persistent source state, publication/jobs/HLS or unrelated refactor was added.
- [ ] User reviews the shared prerequisite. Durable uploads and HLS acquisition can then be planned/implemented independently against this boundary, with shared edits coordinated.
- [ ] Stop here; no implicit permission to implement the next tracks, commit, merge or delegate.

## Planning self-check

- [x] Current source/test/doc contracts inspected; unused plan/task paths confirmed.
- [x] Four ordered tasks, explicit dependencies, acceptance criteria and verification; at most four primary code/test files in any task.
- [x] Personal-project simplicity constraint, accepted ownership decisions and deferred work recorded only as planning context.
- [ ] User approval, implementation and runtime verification remain pending.
