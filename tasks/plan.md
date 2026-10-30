# Plan: Small shared owned-source boundary

Status: Draft for approval; planning only. Tasks: [todo.md](todo.md).

## Goal and scope

Let uploaded and acquired local recordings use the same preparation path without pretending HLS is an upload. Implement only the shared storage/preparation boundary needed before durable uploads and HLS acquisition proceed independently.

The operator approved: one `Audiobook`, a complete owned local recording as the handoff, shared storage allocation, one eventual end-to-end worker, explicit cleanup ownership, persistence owned by the durable-execution track, and integration only after both tracks work independently. These are planning decisions, not additions to `docs/system-design.md`.

Keep this personal-project change small: existing modules, plain maps, fixed filenames and a few ordinary functions. No new Ash resource, module hierarchy, generic pipeline, filesystem abstraction, registry or dependency.

Included:

- Reserve the audiobook directory/identity before a source file or codec is known.
- Allocate a private local-source working directory and validate the completed MP3/M4A handoff.
- Route upload staging and preparation through that same source reference.
- Keep source deletion separate from candidate cleanup and whole-reservation discard.

Excluded: HLS fetching/playlists/segments, jobs, acceptance/lifecycle changes, migrations, publication, downloads, client work, optional metadata/artwork/chapters, encoder/tolerance changes, exhaustive fault/race testing and legacy-file migration tooling.

## Inspected starting point

Baseline: `94bad40` on `chore/expanded-credo-checks`; clean worktree when planning began. `tasks/plan.md` and `tasks/todo.md` were absent. Do not switch branches, create a worktree or change unrelated in-flight quality work as part of planning.

- `Storage.stage_upload/3` currently reserves the directory and copies/probes/syncs the upload together. The returned map and owner marker both contain `upload_path`.
- `resolve_upload/2`, candidate allocation and candidate cleanup all validate that upload-shaped reference. The owner marker cannot represent a reservation without an upload/codec.
- `Media.prepare_upload/3` already prepares and verifies both MP3 and AAC/M4A. Only the source boundary/naming needs changing; normalization and verification remain intact.
- Existing storage and real-media tests already cover copying limits/failures, ownership, collisions, source retention, candidate isolation, normalization, truncation and local-reference attacks. Reuse these rather than build another test harness.
- The Ash resource has a persisted `upload_path`; that field stays unchanged here. The later acceptance boundary can persist an uploaded source reference's relative path there. HLS sources do not need to become persisted upload references.

Sources: [backend spec](../SPEC-audiobook-backend.md), [initiative](../SPEC.md), `backend/AGENTS.md`, existing storage/media code and tests, [local-media documentation](../backend/docs/local-media.md), and backend check commands. No tests/media experiments were run during planning.

## Proposed internal contract

Names below are the proposed small API, not already implemented behavior. Roots, writer destinations and technical options remain trusted server inputs; none is an HTTP contract.

### Reservation

`Storage.reserve_audiobook(metadata, opts)` returns `{:ok, reservation}` with only `audiobook_id` and relative `storage_directory`. Extract existing sanitization, collision, permission and sync behavior; do not rewrite it.

The book owner marker binds the generated identity and directory, not a source path or codec. Change its format explicitly to version 2. Do not add another marker/table for every file. Source and candidate access still validate the owned book plus their narrowly allowed relative paths and private generated directories.

`Storage.discard_reservation(reservation, opts)` is only for a reservation known not to have been accepted. It removes the marker/book directory only when the book contains nothing except that valid marker. It never deletes sources, candidates or unexpected contents to make the directory empty. Stage failure cleanup first discards its own source/attempt, then attempts this empty-reservation cleanup; cleanup refusal preserves the primary error.

### Local-source attempt and completed reference

`Storage.allocate_source_attempt(reservation, opts)` returns a trusted handle for a newly created private `.source-<uuidv7>` directory beneath the reservation. It includes the relative directory and the absolute directory location for technical writers. No caller chooses its name. Creating a reservation/attempt creates no audiobook/job and starts no processing.

A producer writes its finished recording to the fixed `source.mp3` or `source.m4a` inside that directory, without overwriting an existing file. The format is chosen by trusted acquisition code from observed input, not by a client conversion setting. Source-slot allocation does not require knowing that format in advance. HLS-specific scratch files remain the acquisition implementation's responsibility; this boundary provides no segment catalogue.

`Storage.finish_source_attempt(attempt, format, opts)` takes only `:mp3` or `:m4a`, derives the fixed path, validates the owned regular file, hardens private permissions, probes the actual approved codec/container pair and syncs the file/directory before returning `{:ok, source_reference}`. Reuse current upload validation/sync helpers. This is source validation, not normalization, publication or durable job acceptance. No durable 'finished' flag, verification token or extra manifest is required; preparation independently reprobes.

The completed plain-map contract is:

```elixir
%{
  audiobook_id: generated_uuid,
  storage_directory: "Author/Book",
  source_path: "Author/Book/.source-<uuidv7>/source.m4a"
}
```

`Storage.resolve_source(reference, opts)` revalidates the owner marker, exact generated source-directory/fixed-basename shape, containment, symlinks, ownership and private regular-file status. It returns an absolute path only to trusted technical code. No arbitrary relative path under a book counts as a source: masters, covers, candidates and marker files are excluded.

A reference/map is not an unforgeable capability. Safety comes from those filesystem checks and the trusted internal calling boundary, not from having constructed a map. Existing hostile-same-UID/check-use limitations remain; do not claim a new sandbox.

### Preparation and cleanup

- `Storage.stage_upload/3` keeps its upload-specific job: validate filename/input and byte cap, reserve, allocate a source attempt, copy durably and finish the source. It returns the neutral source reference instead of `upload_path`. Sources move from `.upload.<ext>` to the fixed names in generated source directories; no permanent collection/master layout changes.
- Rename `Media.prepare_upload/3` to `Media.prepare_source/3` and `Storage.resolve_upload/2` to `resolve_source/2`; update all callers/tests/docs together. No compatibility aliases: this is a private project without a compatibility requirement.
- Candidate allocation/discard keep their existing operations and sibling `.attempt-<uuidv7>/candidate.<ext>` layout, but validate the source-neutral reference/book ownership instead of requiring `upload_path`. Candidate cleanup must not require the source file to remain present, nor delete it.
- `Storage.discard_source_attempt(attempt, format, opts)` removes only the fixed source filename for that format and its now-empty source directory, after ownership/path checks. It works for incomplete or completed output, including an already-absent file. It never removes the book marker/reservation, candidate attempts, other source attempts or unknown scratch files; unexpected contents cause safe refusal. A completed source reference contains enough information to reconstruct the attempt/format internally, so callers need not persist an absolute path or duplicate handle.
- Before `finish_source_attempt`, the producer owns failure cleanup for its known output/partial files. Upload staging calls the targeted discard on copy/probe/sync failure. Future acquisition does the same for its output and manages its own segment scratch. Preparation still cleans only failed candidates and retains input on success/failure. Successful source cleanup remains an explicit future worker decision, not an automatic part of preparation.

## Compatibility and data ownership

The new marker format and neutral return shape intentionally replace the old internal contract. Version-1 reservations are not adopted, rewritten, deleted or silently trusted. Existing on-disk data must remain untouched; if retaining active old staged sources is required, stop and discuss a small explicit transition rather than adding dual-format readers/migrations speculatively. Generated tests use fresh version-2 reservations.

Do not rename the resource's `upload_path`, change its constraints, fix `mark_ready`, or introduce HLS columns here. Do not add accounts, capabilities, signed references, persistent source-state flags or a catalogue.

## Ordered increments and checkpoints

1. **S1 — Separate audiobook reservation from source ownership** (storage + its tests). Extract reservation and empty discard; keep the existing upload flow working against source-independent ownership checks during this increment.
2. **S2 — Add the owned local-source slot** (storage + its tests). Allocate/finish/resolve/targeted-discard real local MP3/M4A fixtures without going through `stage_upload`.
3. **Checkpoint A:** storage boundary is tested and usable without uploads; review contract before moving callers.
4. **S3 — Use that boundary for upload preparation** (storage/media + their two test files). Move upload staging to the same slots/reference and rename preparation; retain all existing media behavior and regressions. Remove superseded internal upload-only helpers after callers move, not before.
5. **S4 — Document and verify the shared handoff** (local-media.md and a small README pointer if necessary). Final mixed/full checks, then stop for review.

Detailed criteria, dependencies and commands are in `todo.md`. Split any increment that outgrows roughly five primary files or a focused session; do not compensate with a generic framework.

## Verification and parallel handoff

Before implementation, confirm current worktree/baseline, Postgres, FFmpeg/FFprobe and a unique test-database partition. Run the backend compile/assets/CI gates. For each behavior change: failing focused test → smallest implementation → focused tests/compile → diff review. Keep existing tests rather than replace safety assertions with happy paths.

Use ExUnit `:tmp_dir`, existing fixtures and async media/storage tests. Do not mutate application env/cwd or introduce a new test-support hierarchy. New coverage focuses on codec-independent reservation, producer-independent local-source validation, fixed-path/owner/symlink refusal, targeted cleanup, and real MP3/M4A preparation through both entry routes. Do not repeat every existing fault/format/isolation permutation.

At completion, the durable-execution track owns this shared storage/preparation API and later resource/worker work. HLS acquisition can use reserve → allocate → write locally → finish → prepare without changing media policy or inventing upload records. The HLS track owns fetching and acquisition-specific tests; neither track needs new shared schema for this boundary. Coordinate later shared storage edits instead of promising zero conflicts.

No server/browser verification is needed for this technical change. Full CI still includes database/web tests. Keep concurrent work isolated with an unused `MIX_TEST_PARTITION`; no database resets, dependency upgrades, CI changes or borrowed runtime state. Documentation changes stay in task files and local-media API docs, not `docs/system-design.md`.

Approval of this plan is separate from implementation/commit/merge/delegation permission. The main proposals to review are the neutral three-field reference, generated source-directory layout and explicit version-2 marker break.
