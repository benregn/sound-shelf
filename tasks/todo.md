# Tasks: Local upload to verified audiobook master

Status: **Plan approved. T1 complete under the accepted direct-child execution boundary. Review fixes verified; T2 remains incomplete and T3 has not started.**

## Branch-review fix evidence

- The operator narrowed R1 to managed direct-child termination and accepted that TERM-resistant descendants may survive. The native containment prototype was cancelled without integration, dependency changes, permissions, or deployment restrictions. Runner/README now state this boundary; the output-limit regression checks OS termination of a TERM-resistant direct child and fails when its cleanup call is removed.
- R2 adds bounded, single-demuxer-whitelisted container autodetection before the existing forced probe. A real WAV-wrapped MP3 is rejected by probing and staging; removing the independent check makes both regressions fail. Ordinary/decorated MP3, M4A, metadata containing container-like bytes, and real HLS/concat/MOV sentinel controls still pass. Each of the two invocations retains its own timeout/output limits; this is not a single 30-second total deadline.
- R3 requires application/root-owned safe ancestors, retaining the root-owned sticky exception while keeping application-only ownership for private leaves. Removing only the ancestor-owner condition fails injected-ownership traversal regressions; real-filesystem staging/resolution/cleanup remains covered.
- R4 preserves exact `:upload_too_large` and `:empty_upload` errors, closes source/target handles on ordinary failures, and gives the primary validation/copy error precedence over close/cleanup errors. Read/write/target-sync/source-close/target-close injection and sibling/unowned preservation pass; restoring the result collapse fails the exact-error regressions.
- R5 removes the unused reservation flag and duplicated identity/relative paths without changing ownership, durability, cleanup or logging. R6 exposes normalized positive integer audio sample rates and `nil` artwork rates, preserving strict raw numeric-string validation. R7 covers reversed nonnegative, ordered and equal chapter intervals; weakening only the ordering comparison fails the new regression and was restored.
- Parent-run final verification at code commit `436aa16`: focused storage/probe suite passed **46 tests** with each seed **812347** and **764542**; `mix compile --warnings-as-errors`, `mix assets.build`, and `mix ci` passed. Full CI passed **102 tests**, seed **962079**, strict Credo, zero-clone and architecture checks. Earlier strict-Credo findings were corrected in source/tests, not suppressed. No tests were skipped, no thresholds weakened, and no test-owned media child remained in the final process scan.
- Fixes were committed independently. The parent personally reviewed the tests, implementation, ownership/error/close paths, accepted execution limitation, and final gate output. A fresh Luna xhigh review of `bc8ebb4..436aa16` and README found no introduced P1/P2 issues after recheck; the pre-existing caller-test failure-cleanup gap was also corrected. Completion of these review fixes does not complete the broader T2 fault/race matrix or authorize T3.

## T1 baseline and stop-gate evidence

- User approved the plan and separately authorized repairing the pre-existing CI alias-ordering failure. Commit `bf4477b` fixes only that ordering.
- Baseline `mix compile --warnings-as-errors` and `mix assets.build` passed. After the prerequisite fix, `mix ci` passed: 56 tests, Credo, duplication and architecture checks.
- Installed FFmpeg/FFprobe: 8.1.1. MOV demuxer exposes `enable_drefs` and `use_absolute_path`, both defaulting to false. The implementation explicitly disables both and forces the approved demuxer; real hostile-fixture tests now pass.
- A controlled built-in-port experiment started `/bin/sleep` with an argument array, obtained its owned OS PID, closed the port, then checked that exact PID using `/bin/kill -0`. The child was still alive. The experiment explicitly sent SIGKILL to its own child afterward. Closing a port is therefore not sufficient termination evidence on this host.
- The user explicitly approved adding **erlexec**; resolved/locked 2.5.0 without upgrading other dependencies. Run it unprivileged: no root, sudo, SUID, capabilities or user switching. Native process ownership is distinct from filesystem/network isolation. Upstream: https://github.com/saleyn/erlexec.
- RED: the initial five tests failed without the modules; later malformed-output, diagnostic-cap and QuickTime-container regressions failed before fixes. GREEN: 20 new async tests exercise real codecs, tags/chapters/artwork, invalid JSON and output caps, shell-free argv/null stdin, timeout/TERM resistance, caller/runner death, isolated VM shutdown and hostile references. Each filesystem test uses ExUnit `:tmp_dir`; outside sentinels are in sibling directories beneath it.
- Positive controls prove MOV aliases/concat can block on test-owned FIFO sentinels and unconstrained HLS can reach the test's own loopback listener. Mutation review found that absolute concat paths were also protected by concat's default safe mode; strengthened the fixture to use a safe-looking relative symlink into the sibling sentinel. Removing the forced demuxer now fails that regression; restored the control afterward.
- An erlexec 2.5.0 `stop/1` race with short-lived commands lost exit acknowledgement. Explicit TERM/KILL through the owned handle avoids that API race; tests verify OS termination rather than equating an Erlang monitor with reaping. Native dependency shutdown uses an isolated VM, not shared application state.
- Final gates: `mix compile --warnings-as-errors`, `mix assets.build`, and `mix ci` pass (76 tests; seed 764542; Credo, zero-clone and architecture checks clean). Full suite also passes seed 812347. No tests skipped and no thresholds weakened. Implementation/limits and upstream sources are documented in `backend/README.md`.
- Only the five planned primary files, the expressly approved dependency/lock entries, README and this status update are part of T1. No Ash/resource/storage/job/UI changes; T2 and later tasks remain pending.

## Execution rules

- Implement only the local-upload milestone in the plan. HLS, remote-cover fetching, extension submission, and the web-library UI are not completed by this checklist.
- Commands below run from `backend/`. Proposed new test paths become executable as their tasks are implemented; they were not run during planning.
- Before T1, read applicable skills/instructions, capture a baseline with `mix compile --warnings-as-errors`, `mix assets.build`, and `mix ci`, and record environmental failures without changing quality gates. Confirm Postgres, `ffmpeg -version`, and `ffprobe -version`.
- For each task: write a failing regression/behavior test, implement the smallest change, run the listed tests and `mix compile --warnings-as-errors`, inspect the diff, and update relevant docs. Use existing DataCase/ConnCase/generator conventions. Do not mark tasks complete from mocked media alone.
- Each task lists at most about five primary files, including tests/generated artifacts. If more are needed, split the increment before implementation. T7a/T7b split the infrastructure prerequisite from the complete durable behavior; T7a alone does not deliver a processing feature.
- Oban is already declared as `~> 2.24` and locked to 2.24.2. Reuse it; only its missing migration/runtime wiring remain. Do not reinstall/upgrade it or alter unrelated dependencies, CI, auth, or introduce cleanup subsystems/execution-history tables.
- All tests in this milestone use `async: true`. Inject per-test configuration/dependencies; never mutate application environment or serialize tests to accommodate shared state. Use unique supervised Oban instances with isolated job data, owned temporary roots, scoped event capture, and explicit sandbox allowances. Genuine independently committed race tests require a uniquely owned database/schema and isolated Repo/Oban routing; no shared sandbox mode, global locks, unscoped truncation, or `async: false` fallback.

- Every filesystem test must use ExUnit's `:tmp_dir` tag (`@tag`, `@describetag`, or `@moduletag`) and consume `%{tmp_dir: tmp_dir}` from context. Derive writable fixtures, storage/staging/candidate roots, fake executables, and sentinels beneath it; fixture helpers accept that root and never allocate their own temporary directories. Simulated outside-storage targets belong in sibling directories still beneath `tmp_dir`, not in real application/user paths. No custom temporary-directory allocator, shared writable fixture root, or `System.tmp_dir!()` substitute.

## Phase 1: Safe staged source to verified MP3

### T1 — Probe a local upload with bounded, isolated execution

**Description:** Exercise real FFprobe through a managed executable runner, accepting only MP3/MP3 and M4A/AAC content. Retire local-read/network/process-lifetime risks before integration.

**Acceptance criteria:**
- [x] A single backend-owned format allowlist drives narrow demuxer/codec validation; valid MP3/M4A probe into bounded typed results containing duration, streams, tags, chapters, and artwork information. Spoofed extensions/MIME, wrong codecs/containers, malformed output, and unsupported bytes fail safely.
- [x] Argument-array invocation has finite wall time/output, safe diagnostics, no shell/standard-input interaction, and proven owned-process termination on timeout and caller exit. Nonzero exit and oversized probe output cannot become successful media results.
- [x] Hostile playlist/concat/disguised-M4A/external-reference fixtures cannot fetch network data or read an unrelated sentinel file. Forced demuxers/reference-disabling controls are verified against the installed build; inability to enforce them stops implementation for approval, not a weakened test.

**Verification:**
- [x] `mix test test/sound_shelf/media/probe_test.exs`
- [x] `mix compile --warnings-as-errors`
- [x] Inspect real subprocess behavior/options and sentinel access evidence; confirm no owned child remains after the controlled timeout/owner-exit tests. No private files or services are used as attack targets.

**Dependencies:** None; baseline/prerequisite checks above.

**Files likely touched:**
- `backend/lib/sound_shelf/media/runner.ex` (new)
- `backend/lib/sound_shelf/media/probe.ex` (new)
- `backend/lib/sound_shelf/media/upload_formats.ex` (new)
- `backend/test/sound_shelf/media/probe_test.exs` (new)
- `backend/test/support/media_fixtures.ex` (new)

**Estimated scope:** Medium; five files. Security feasibility gate; stop rather than expanding containment scope unapproved.

### T2 — Stage a supported upload into an owned durable reservation

**Description:** Turn a trusted server-side upload handle into an owned staged reference without creating a record or starting work. Use the T1 probe on the copied source.

**Acceptance criteria:**
- [ ] Allocate a server UUIDv7 and reserve sanitized `Author/Book title` storage, with a suffix on collisions, restricted permissions, and ownership evidence tied to the future record. Copy bytes durably before returning a staged reference; never rely on the request's temporary file lifetime.
- [ ] Default to a configurable **1 GiB (1,073,741,824 bytes)** cap, enforce it while copying, then validate actual format using the shared allowlist. Async tests inject small limits to exercise below/exactly/above-cap cases without global configuration changes or gigabyte fixtures. Staging alone leaves no audiobook/job; failed copies/probes clean up only this attempt's owned reservation and log cleanup failures safely.
- [ ] Root escapes, traversal, symlinks, unowned paths, unsafe filenames, and collisions cannot overwrite/read/delete another book. Source references are relative and reusable after the originating caller exits.

**Verification:**
- [x] `mix test test/sound_shelf/storage_test.exs test/sound_shelf/media/probe_test.exs` — 34 passed with seeds 812347 and 764542.
- [x] `mix compile --warnings-as-errors`; `mix assets.build`; `mix ci` — 90 tests passed, Credo, duplication, and architecture checks clean.
- [x] Generated MP3/M4A staging, original deletion and caller exit, owned-source re-probe, collisions, symlink refusal/replacement, and failed-cleanup warning exercised.

**Remaining evidence:** The full adversarial/fault-injection matrix in the implementation guide remains incomplete, including controlled check/use replacements, source growth/collision edge cases, and deterministic open/later file-sync/directory-sync failures. Review fixes now cover copy read/write/target-sync and source/target-close failures, but do not complete T2; keep its acceptance criteria open.

**Dependencies:** T1.

**Files likely touched:**
- `backend/lib/sound_shelf/storage.ex` (new)
- `backend/test/sound_shelf/storage_test.exs` (new)
- `backend/config/runtime.exs`
- `backend/README.md`

**Estimated scope:** Medium; four files.

### T3 — Produce a verified normalized MP3 candidate

**Description:** Run a staged MP3 through loudness measurement, one lossy output encode, and complete candidate verification, without publishing it or pretending it is ready.

**Acceptance criteria:**
- [ ] Prepare MP3 output at the proposed −16 LUFS target with documented encoder/true-peak settings, preserving supported input rate/channel layout and applying entered title/author. Measurement is not an extra lossy intermediate encode.
- [ ] Write only to an owned candidate on the destination filesystem. Full decoding, expected codec/container, nonzero source-relative duration, approved tags, and measured normalization must pass before returning a verified result.
- [ ] Abnormal exit, corrupt/empty/truncated output, unexpected probe shape, and timeout return bounded redacted errors and cannot produce a verified result or publication. Stop managed processes cleanly.

**Verification:**
- [ ] `mix test test/sound_shelf/media/master_test.exs test/sound_shelf/media/probe_test.exs`
- [ ] `mix compile --warnings-as-errors`
- [ ] Independently probe/decode and measure the generated candidate. Confirm loudness/duration assertions fail on deliberately corrupt/truncated fixtures, not just on mocked command results.

**Dependencies:** T1, T2.

**Files likely touched:**
- `backend/lib/sound_shelf/media.ex` (new)
- `backend/lib/sound_shelf/media/verification.ex` (new)
- `backend/test/sound_shelf/media/master_test.exs` (new)
- `backend/test/support/media_fixtures.ex`
- `backend/README.md`

**Estimated scope:** Medium; five files.

### Checkpoint A — Safe local-media feasibility

- [ ] T1–T3 tests pass with actual FFmpeg/FFprobe and isolated storage; all filesystem tests use ExUnit's `:tmp_dir` context, including generated fixtures and sentinel targets.
- [ ] `mix compile --warnings-as-errors`, `mix assets.build`, and `mix ci` pass, or baseline/environmental blockers are explicitly identified.
- [ ] Demonstrate staged source → verified MP3 candidate; no database-ready shortcut, remote fetching, or uncontrolled subprocess remains.
- [ ] Human review of containment evidence, defaults, and any blockers before queue integration. No security policy/dependency expansion without approval.

## Phase 2: Supported masters and Ash invariants

### T4 — Preserve AAC, approved metadata, chapters, and existing artwork

**Description:** Extend the real preparation path to AAC-in-M4A and fixture-test preservation for both supported output formats.

**Acceptance criteria:**
- [ ] AAC inputs produce AAC/M4A, MP3 remains MP3, both normalize/verify using the same policy, and unsupported combinations remain rejected. No blanket conversion to AAC or user-facing format controls appear.
- [ ] Entered title/author take precedence; optional series has a documented container-compatible mapping. Supported unrelated tags and chapters survive, and absent series does not cause invented metadata. Unsupported mappings are documented rather than claimed preserved.
- [ ] Existing embedded artwork is retained where practical without another lossy audio encode; inability to preserve optional artwork does not invalidate usable verified audio. Supplied remote-cover inputs/fetches are not added in this milestone.

**Verification:**
- [ ] `mix test test/sound_shelf/media/master_test.exs`
- [ ] `mix compile --warnings-as-errors`
- [ ] Probe generated MP3/M4A fixtures for tags, chapter timings, attached artwork, duration, and loudness; inspect the actual command sequence for extra audio encodes and unintended resampling.

**Dependencies:** T3.

**Files likely touched:**
- `backend/lib/sound_shelf/media.ex`
- `backend/lib/sound_shelf/media/verification.ex`
- `backend/test/sound_shelf/media/master_test.exs`
- `backend/test/support/media_fixtures.ex`
- `backend/README.md`

**Estimated scope:** Medium; five files. Split further if container-specific preservation needs more than one focused increment.

### T5 — Accept reviewed metadata through a private staged-source boundary

**Description:** Adapt the existing regular `accept_upload` action to accept T2's trusted staged reference/identity privately, rejecting ordinary privileged parameters. Preserve existing real-action test conventions.

**Acceptance criteria:**
- [ ] Required nonblank title/author and bounded optional series/source URL are enforced by Ash. Metadata inputs cannot set identity, state, activity, errors, master/storage/upload paths, or execution data; internal staged-source/identity inputs use private arguments and verified ownership.
- [ ] A valid stage becomes one processing record with immutable approved metadata/reservation; unknown/invalid metadata and forged/mismatched staged ownership fail without altering another reservation. Filesystem staging remains outside the resource transaction; abandoned/rejected owned stages have best-effort cleanup at the trusted boundary.
- [ ] Existing action/generator tests use the actual new contract and retain negative/stale-state coverage. Do not keep a public arbitrary-path compatibility route or add a service wrapper around domain rules.

**Verification:**
- [ ] `mix test test/sound_shelf/library/audiobook_test.exs test/sound_shelf/library/generator_test.exs`
- [ ] `mix compile --warnings-as-errors`
- [ ] Stage a generated upload, invoke `SoundShelf.Library.accept_upload` with private staged data, and inspect the record/owned reservation. Verify privileged ordinary inputs cannot perform the same handoff.

**Dependencies:** T2. This refines existing record acceptance; durable job acceptance is not claimed until T7b.

**Files likely touched:**
- `backend/lib/sound_shelf/library/audiobook.ex`
- `backend/lib/sound_shelf/library/audiobook/changes/staged_upload.ex` (new)
- `backend/test/support/generator.ex`
- `backend/test/sound_shelf/library/generator_test.exs`
- `backend/test/sound_shelf/library/audiobook_test.exs`

**Estimated scope:** Medium; five files.

### T6 — Retain the source through readiness until confirmed cleanup

**Description:** Correct the current premature source clearing, add a dedicated internal clear-source action, and exercise preparation → readiness → confirmed source removal through real actions.

**Acceptance criteria:**
- [ ] `mark_ready` retains `upload_path`; only the dedicated private cleanup action clears it after the technical caller confirms owned deletion or already-absent status. The resource itself still performs no filesystem/media operations.
- [ ] Clear-source refuses processing/failed items and ordinary public proof/path input. Persisted-state lifecycle/activity guards, metadata immutability, unique paths, and ready-master constraints remain enforced.
- [ ] Database/action tests cover ready-with-retained-source and ready-with-cleared-source. Existing premature-clearing assertions become stronger two-step retention tests, not removed safety coverage. No migration is introduced solely for behavior the current constraint already permits.

**Verification:**
- [ ] `mix test test/sound_shelf/library/audiobook_test.exs test/sound_shelf/library/audiobook_database_test.exs`
- [ ] `mix compile --warnings-as-errors`
- [ ] Exercise a real verified candidate with the internal lifecycle path and confirm source reference/file survive readiness until the cleanup step succeeds.

**Dependencies:** T4, T5.

**Files likely touched:**
- `backend/lib/sound_shelf/library/audiobook.ex`
- `backend/lib/sound_shelf/library.ex`
- `backend/test/sound_shelf/library/audiobook_test.exs`
- `backend/test/sound_shelf/library/audiobook_database_test.exs`

**Estimated scope:** Medium; four files.

### Checkpoint B — Supported upload invariants

- [ ] Both MP3 and M4A real-media paths pass preservation/verification tests.
- [ ] Private staged acceptance, source retention, and stale/privileged action tests pass; metadata remains immutable.
- [ ] `mix compile --warnings-as-errors`, `mix assets.build`, and `mix ci` pass.
- [ ] Review unsupported tag/artwork mappings and remaining scope; no claim of durable execution yet.

## Phase 3: Complete durable upload path

### T7a — Wire the existing Oban dependency for durable imports

**Description:** Small runtime/schema prerequisite for T7b, not a standalone feature. The user has already added and locked Oban; complete only its migration, supervision, queue configuration, and async-isolated test support.

**Acceptance criteria:**
- [ ] Inspect the existing Oban declaration/lock and use the official docs for locked version 2.24.2 to add its documented forward migration. Do not re-add, replace, or upgrade the dependency; no regeneration or unrelated lockfile changes.
- [ ] Oban uses `SoundShelf.Repo`, starts after Repo under the existing supervisor, and has an import queue with concurrency one for this single managed application. No extra orchestration/cleanup queue is introduced.
- [ ] Existing startup/database setup/gates remain functional. Test defaults stay fixed; extend existing DataCase support for unique supervised Oban instances, isolated job data, and explicit sandbox allowances while every test remains `async: true`. No shared test-mode/config toggles, stub worker, or false processing-success path.

**Verification:**
- [ ] Apply the required migration only to an explicitly selected disposable/test database; run `mix test` and inspect startup/Oban schema.
- [ ] `mix compile --warnings-as-errors`
- [ ] Inspect the migration and supervised Oban/queue configuration; verify the existing dependency/lock entries are unchanged. Check that concurrent test instances cannot consume each other's jobs. Do not run database setup against an unspecified existing operator database.

**Dependencies:** T4, T6.

**Files likely touched:**
- `backend/config/config.exs`
- `backend/config/test.exs`
- `backend/lib/sound_shelf/application.ex`
- `backend/priv/repo/migrations/<timestamp>_add_oban.exs` (new)
- `backend/test/support/data_case.ex`

**Estimated scope:** Medium; five files including the required migration. Read `mix.exs`/`mix.lock`; no dependency edit is planned.

### T7b — Complete an approved upload through one durable job

**Description:** Connect trusted staged acceptance to transactional Oban insertion and the real preparation/publication/lifecycle path. This is the first complete asynchronous product slice.

**Acceptance criteria:**
- [ ] The create action's transactional hook commits exactly the intended audiobook/job together or neither. Job args contain only the audiobook ID; staging exists durably before visibility. Force job-insertion/commit failures and verify no runnable orphan, no foreign cleanup, and safe handling of uncertain commit outcomes.
- [ ] A real worker reloads the record and runs owned-source resolution → preparation → verification → atomic publication → guarded readiness → cleanup outside database transactions. Only verified owned output becomes ready; no unfinished candidate is published or exposed.
- [ ] Accepting caller termination cannot stop the job or remove its staged source. Async tests use per-test Oban controls/identities, isolated job data/roots, explicit worker sandbox allowances, injected technical options, and real short media. Terminate the accepting caller, not the sandbox owner; no global config mutation or fake-ready worker is used to claim success.

**Verification:**
- [ ] `mix test test/sound_shelf/library/upload_import_test.exs test/sound_shelf/library/audiobook_test.exs`
- [ ] `mix compile --warnings-as-errors`
- [ ] Run one generated MP3 and M4A through the managed application, exit the accepting caller, and observe ready records plus playable owned masters. Inspect commit-failure injection and transaction boundaries.

**Dependencies:** T4, T5, T6, T7a.

**Files likely touched:**
- `backend/lib/sound_shelf/library/audiobook.ex`
- `backend/lib/sound_shelf/library/audiobook/changes/enqueue_import.ex` (new)
- `backend/lib/sound_shelf/workers/import_audiobook.ex` (new)
- `backend/test/sound_shelf/library/upload_import_test.exs` (new)

**Estimated scope:** Medium; four files, reusing completed technical modules/actions and T7a's async-isolated test support.

### T8 — Retry failed uploads without duplicate active execution

**Description:** Exercise two accepted imports through a real serial processor and add bounded automatic attempts plus transactional manual retry on the same record.

**Acceptance criteria:**
- [ ] Three total automatic attempts retain durable source/metadata/reservation. Intermediate ordinary failures leave processing with actual retry-scheduled job truth; terminal exhaustion safely records failure. No percentages, persistent job-stage states, or custom recovery scheduler appear.
- [ ] Manual retry checks persisted failed state, refuses existing active work, and commits its processing transition/job together or neither. Concurrent/stale retry requests cannot both win or leave a jobless processing record after insertion conflict/failure.
- [ ] A per-test real Oban processor runs two imports without overlapping acquisition/preparation while the test itself remains `async: true`. Tests distinguish actual job states from stale activity, including processing with no runnable job. Use isolated jobs, explicit connection ownership, and bounded message barriers; no shared processor/config mutation, serialized-test fallback, or inference from calling a helper twice.

**Verification:**
- [ ] `mix test test/sound_shelf/library/import_retry_test.exs test/sound_shelf/library/import_execution_test.exs`
- [ ] `mix compile --warnings-as-errors`
- [ ] Observe failure exhaustion and same-ID retry success; inspect real processor barriers/events and race outcomes. Genuine committed races use independently owned connections in a uniquely owned database/schema with isolated Repo/Oban routing and scoped teardown. Run retry/execution suites together with multiple seeds to verify async isolation; never rely on tasks sharing a single sandbox connection as proof of a database race.

**Dependencies:** T7b.

**Files likely touched:**
- `backend/lib/sound_shelf/library/audiobook.ex`
- `backend/lib/sound_shelf/library/audiobook/changes/enqueue_import.ex`
- `backend/lib/sound_shelf/workers/import_audiobook.ex`
- `backend/test/sound_shelf/library/import_retry_test.exs` (new)
- `backend/test/sound_shelf/library/import_execution_test.exs` (new)

**Estimated scope:** Medium; five files. Split serialization and retry-race tests into separate increments if they exceed a focused session.

### Checkpoint C — Durable browser-independent processing

- [ ] T7a/T7b/T8 pass, including a real asynchronous upload, caller exit, rollback, bounded exhaustion, serial execution, and concurrent manual retry.
- [ ] Approved metadata/identity/reservation remain unchanged across attempts.
- [ ] `mix compile --warnings-as-errors`, `mix assets.build`, and `mix ci` pass.
- [ ] Review actual Ash/Oban transaction behavior and execution evidence; don't treat insertion-only or mocked-worker tests as end-to-end proof. All milestone tests remain `async: true`; repeated mixed-suite runs show no global configuration, processor, filesystem, or database leakage.

## Phase 4: Safe recovery, cleanup, and downloads

### T9 — Reuse a verified master after publication interruption

**Description:** Inject failure between atomic publication and the ready update, then rerun the job without acquiring/preparing the audio again.

**Acceptance criteria:**
- [ ] A job rerun recognizes only its exact owned publication, re-verifies relevant codec/container, metadata, duration, loudness, and decodability, and safely completes readiness without another lossy encode.
- [ ] A partial, corrupt, mismatched, symlinked, or unrelated existing file cannot count as a finished master or be overwritten as another book. Retry preserves its reserved readable paths; publication stays on the destination filesystem.
- [ ] Ready-record duplicate delivery performs no encoding/state regression; lifecycle conflicts fail safely. No new stage checkpoints, file registry, reconciliation loop, or automatic hard-crash repair promise is introduced.

**Verification:**
- [ ] `mix test test/sound_shelf/library/publication_test.exs test/sound_shelf/storage_test.exs`
- [ ] `mix compile --warnings-as-errors`
- [ ] Force the post-rename/pre-ready failure and inspect the rerun's actual command trace to prove no encoding. Confirm adversarial existing-file fixtures fail verification.

**Dependencies:** T8.

**Files likely touched:**
- `backend/lib/sound_shelf/storage.ex`
- `backend/lib/sound_shelf/media/verification.ex`
- `backend/lib/sound_shelf/workers/import_audiobook.ex`
- `backend/test/sound_shelf/library/publication_test.exs` (new)

**Estimated scope:** Medium; four files.

### T10 — Keep ready audio successful when cleanup fails

**Description:** Exercise the full post-ready cleanup path under deletion, already-absent, permission, ownership, and source-reference-update failures.

**Acceptance criteria:**
- [ ] Publication and `mark_ready` precede cleanup. Failed source deletion leaves ready audio and a retained source reference, logs a safe warning, and returns job success without another acquisition/encode attempt.
- [ ] Source reference clears only after confirmed owned deletion/already-absent status. If the clear action fails, preserve readiness and job success; replay on a ready record remains safe and does not encode again.
- [ ] Cleanup is limited to owned source/candidates and never follows a symlink, deletes an unowned path, or removes the master/cover by broad directory deletion. Failed audio attempts retain their source; temporary leftovers require no periodic cleanup subsystem.

**Verification:**
- [ ] `mix test test/sound_shelf/library/import_cleanup_test.exs test/sound_shelf/library/audiobook_test.exs`
- [ ] `mix compile --warnings-as-errors`
- [ ] Inject deletion/reference-clear failures after a real short-media job; confirm ready master remains playable, job completed, source-reference truth is preserved, and command count does not increase.

**Dependencies:** T6, T9.

**Files likely touched:**
- `backend/lib/sound_shelf/storage.ex`
- `backend/lib/sound_shelf/workers/import_audiobook.ex`
- `backend/test/sound_shelf/library/import_cleanup_test.exs` (new)
- `backend/test/sound_shelf/library/audiobook_test.exs`

**Estimated scope:** Medium; four files.

### T11 — Download a ready owned master by audiobook ID

**Description:** Add the backend-owned master route without building a library UI or accepting client paths.

**Acceptance criteria:**
- [ ] `GET /audiobooks/:id/download` resolves the domain record and owned master server-side and returns the correct MP3/M4A bytes, media type, and safely generated attachment filename. No storage root becomes a static directory and no query parameter chooses a path.
- [ ] Unknown/malformed IDs return not found, non-ready records return 409, and missing/unreadable/unowned ready files return an actionable non-success unavailable response. Temporary candidates and staged sources are never downloadable.
- [ ] Existing Phoenix browser/security-header protections remain intact. Long or malicious metadata cannot inject headers or escape ownership checks; ready records remain downloadable after nonfatal cleanup failures.

**Verification:**
- [ ] `mix test test/sound_shelf_web/controllers/audiobook_download_controller_test.exs test/sound_shelf/storage_test.exs`
- [ ] `mix compile --warnings-as-errors`
- [ ] Retrieve a real ready master from the running app, compare it with the stored file, play it, and check unavailable/non-ready responses. This does not claim browser upload/form verification.

**Dependencies:** T9, T10.

**Files likely touched:**
- `backend/lib/sound_shelf_web/router.ex`
- `backend/lib/sound_shelf_web/controllers/audiobook_download_controller.ex` (new)
- `backend/lib/sound_shelf/storage.ex`
- `backend/test/sound_shelf_web/controllers/audiobook_download_controller_test.exs` (new)

**Estimated scope:** Medium; four files.

### Checkpoint D — Recovery and file access

- [ ] Publication-window, cleanup, source-clear, ownership/collision, missing-file, and download regression tests pass.
- [ ] Fault injection proves no duplicate encoding or loss of a usable master after readiness.
- [ ] `mix compile --warnings-as-errors`, `mix assets.build`, and `mix ci` pass.
- [ ] Review filesystem security, internal action exposure, and bounded/redacted application/Oban diagnostics before real-book verification.

## Phase 5: Real-media evidence and handoff

### T12 — Verify a real local audiobook and document recovery

**Description:** Complete the upload milestone with representative real media, final regression gates, and a concise operator procedure; keep the remaining backend/client requirements visible.

**Acceptance criteria:**
- [ ] Automated end-to-end MP3/M4A runs and an authorized real local audiobook complete through staging/domain acceptance/real worker/publication/download. Exit the accepting caller during processing, then inspect/play/download the resulting master; record versions, settings, duration, measured normalization, tags/chapters/artwork actually observed, and any errors without private paths/media/session data.
- [ ] Document runtime storage/limits, the trusted local acceptance procedure, ordinary failure/retry behavior, and rare hard-crash intervention: inspect actual jobs, confirm no owned worker/subprocess is active, then use guarded existing failure/retry actions. No direct SQL state repair, blind retry, or automatic recovery guarantee.
- [ ] All applicable B1–B10 upload assertions and unchanged regression gates pass. Explicitly list HLS/remote-cover/extension-request/browser-upload cases as deferred, not passed. Finish code-quality/security/scope review without suppressions, test removal, or extra dependencies.

**Verification:**
- [ ] `mix test test/sound_shelf/library/upload_end_to_end_test.exs`
- [ ] `mix compile --warnings-as-errors && mix assets.build && mix ci`
- [ ] Perform and record the real-file run and read back the recovery procedure against tested lifecycle guards. Confirm only redistributable/generated fixtures and secret-free evidence are committed.

**Dependencies:** T8, T11.

**Files likely touched:**
- `backend/test/sound_shelf/library/upload_end_to_end_test.exs` (new)
- `backend/test/support/media_fixtures.ex`
- `backend/README.md`
- `backend/docs/upload-verification.md` (new)
- `docs/system-design.md` (only implementation decisions worth preserving)

**Estimated scope:** Medium; five files, primarily integration evidence/docs.

### Checkpoint E — Human acceptance

- [ ] Full backend checks and applicable upload acceptance cases pass with recorded runtime evidence.
- [ ] Real local input produced an independently readable, playable master at its documented relative author/book path, downloadable by ID.
- [ ] No remote-media requests, upload HTTP endpoint, library UI, accounts, deletion, or unplanned framework/scheduler was introduced.
- [ ] Deferred spec obligations and any environmental/verification gaps are explicit.
- [ ] Human reviews and accepts the implementation before merge/deploy. Task completion alone does not authorize deployment or destructive cleanup.
