# Durable-upload implementation tasks

Implementation is authorized by the operator's current request. Work sequentially with fresh Herdr implementation/review agents, one stacked branch per task; fix required review findings before advancing. Read [plan.md](plan.md) for contracts, defaults, source ownership, scope limits and official references. Its planning-only statements describe the original planning session, not this implementation authorization. Remote-cover/HLS approval gates still apply.

## Implementation status

- **U1 complete / review accepted**, `feat/upload-u1-lifecycle`, draft PR #33, stacked on `plan/durable-local-upload` (`1caa6cc`). Fresh MiniMax implementation and Codex review; reviewer independently passed 75 focused / 235 full tests, isolated `mix ci`, compile and migration check. Ready-guard mutation caused 5 failures, restored cleanly. Snapshot preserves original attributes/identities/six checks; isolated DB has ten validated checks. Read-only dev inspection: zero rows, no U1 migration applied. Populated legacy migration remains untested; do not migrate operator data without inspection.
- **U2 complete / review accepted**, `feat/upload-u2-publication`, draft PR #34, stacked on U1 (`825e9f1`). Fresh MiniMax implementation and Codex review: independent 51 storage tests, compile/format green; basename mutation caused 7 failures, restored byte-for-byte. Implementation also passed 242 full tests / isolated `mix ci`; APFS hard-link inode/link-count proof. Required documentation correction fixed at `244f1a2` and re-reviewed APPROVE; no remaining blockers.
- **U3 complete / review accepted**, `feat/upload-u3-master-verification`, draft PR #36, stacked on U2 (`678014f`). Fresh MiniMax implementation and Codex reviewer independently passed 129 focused / 250 full tests, isolated `mix ci` and compile; callback-guard mutation failed 3 tests, restored byte-for-byte. No required findings. **Checkpoint A passed** for generated private technical foundations only; no real-upload cleanup or usable-release claim.
- **P1 complete / review accepted**, `feat/upload-p1-metadata`, draft PR #37, stacked on U3 (`a77ebc1`). Fresh MiniMax implementation / Codex review APPROVE, no required findings. Independent 84 master/probe tests and compile/format passed; skipping tag verification failed both loss tests, removing audio mapping reproduced decorated-source duration mismatch, restored byte-for-byte and affected tests passed. Implementation also passed 135 media-storage / 256 full isolated CI tests. Supported source tags: album/comment/date/genre/composer with approved entered-value precedence. Generated fixtures only; chapters/artwork remain P2/P3 prerequisites.
- **P2 complete / review accepted**, `feat/upload-p2-chapters`, draft PR #41, stacked on P1 (`809fa28`). Fresh MiniMax implementation / Codex review APPROVE, no required findings. Independent 89 master/probe tests, compile/format; inverted chapter-match condition failed two controls, restored byte-for-byte and three targeted tests passed. Implementation also passed 140 media-storage / 261 full isolated CI tests. Explicit chapter mapping/shared count-order-title-time verification, rate-aware MP3 delay tolerance and M4A 50 ms. Generated evidence only; no original cleanup approval.
- **P3a complete / review accepted**, `feat/upload-p3a-cover-warning`, draft PR #43, stacked on P2 (`967af00`). Fresh MiniMax implementation / Codex review APPROVE, no required findings. Independent 84 focused tests, compile/format/migration check; guard mutation caused 4 failures, restored byte-for-byte then tests green. Nullable bounded private processing-only warning survives ready and retry, separate from audio error. Snapshot/migration preserve existing checks/identities. Implementation also passed 270 full CI tests, isolated migration only; no dev/operator migration.
- **P3b complete / review accepted locally**, `feat/upload-p3b-attached-artwork`, draft PR #44, stacked on P3a (`2cf26a6`). Implementation `fd99f4f`, required replacement-image regression fix `8126d33`; fresh MiniMax / Codex review APPROVE after fix. Independent 96 focused tests, compile/format; exact payload-check `and`→`or` mutation now fails both new controls (MP3/M4A candidate/master), restored byte-for-byte. Prior independent 86 library / 275 full CI passed; implementer also passed updated 277 full CI. Single attached JPEG presence/disposition/codec/payload preserved; documented unsupported cases produce separate warning. **Checkpoint P accepted** for generated fixtures only, no worker/source-deletion/usable-release claim.
- **Push blocker resolved** after operator requested continuation: P3b through `d2adbc7` is pushed. No auth/remote configuration changed.
- **U4 complete / review accepted in round 1/2**, `feat/upload-u4-oban`, draft PR #46, stacked on P3b (`16da8fe`). Fresh MiniMax / Codex APPROVE, no required findings. Independent 7 isolated tests, dev/prod warnings-as-errors and format green; queue-limit mutation failed as expected, restored byte-for-byte. Installed 2.24.2 APIs/manual mode verified. Implementation also passed 284 CI tests and isolated migration up/down. Oban after Repo, Basic `imports: 1`, Lifeline 24h, one-consuming-node/time-based duplicate risk documented; no real concurrency claim, worker/enqueue or dev/operator migration.
- **U5 complete / accepted in final round 2/2**, `feat/upload-u5-staged-acceptance`, draft PR #48, stacked on U4 (`e02fce8`). Fresh MiniMax / Codex APPROVE after uncertainty fix `cc91909`. Private staged identity, synthetic real-action generator and known-rejection cleanup; committed/duplicate identities kept. Unknown/Framework/non-invalid changesets retain source (no uncertain replay), classified before cleanup; one caller cleanup path for pre-action known rejection. Independent 107 focused tests plus extended original-hook reproduction, compile/format green; unknown-cleanup mutation failed both regressions, byte-restored. Prior independent 291 full CI; implementer updated 293 CI green. No transport-level commit-loss simulation; no enqueue/worker/UI yet.
- **U6 complete / accepted in final round 2/2**, `feat/upload-u6-import-worker`, draft PR #49, stacked on U5 (`26ba57e`), fixes `fc07c2c` pushed. Fresh MiniMax / Codex APPROVE after cleanup-exception guards and removal of test global config/Credo suppression. Independent 30 focused tests, compile/format/strict Credo; original clear-exception injection now returns success with retained reference, byte-restored. Prior independent 309 full CI; implementation updated 314 CI. Generated decorated final-master preservation checked while original exists, then checked cleanup/clear; rerun no new encode, supported-content loss fails/source retained. Publication ordering simulated, not concurrency proof; no acceptance enqueue until U6b. Implementation was not test-first; load-bearing mutations caught regressions.
- **U6b complete / accepted in round 1/2**, `feat/upload-u6b-transactional-enqueue`, draft PR #51, stacked on U6 (`a0e9ae1`), implementation `00dee7f` pushed. Fresh MiniMax / Codex APPROVE, no required findings or extra simplification. Independent 75 focused / 319 full isolated CI and all gates; conflict-acceptance mutation caught, byte-restored. Explicit transactional same-Repo after_action row/job acceptance and rollback, ID-only args/three attempts/active uniqueness, U5 uncertainty safety preserved. **Checkpoint B PASS** for generated MP3/M4A preservation/publication reuse/checked cleanup. Child runs in shared Sandbox, not independent-connection commit proof; no real queue concurrency/browser claim.
- **U7 complete / accepted in final round 2/2**, `feat/upload-u7-job-outcomes`, draft PR #52, stacked on U6b (`84a2e61`), regression fix `2a6ce4a` pushed. Fresh MiniMax / Codex APPROVE after terminal ordinary-exception test gap fixed. Independent 35 focused tests, compile/format; exact wrong-message mutation now fails only new test, byte-restored. Prior independent 331 CI, author updated 332 CI. Real drains prove persisted three-attempt retries/exhaustion; synchronous filtered adapter uses fixed safe diagnostics and guarded Ash writes. Timeout coverage producer-shaped metadata, not live timeout. No recovery loop.
- **U8 complete / accepted in round 1/2**, `feat/upload-u8-manual-retry`, draft PR #53, stacked on U7 (`9560ed5`), implementation `aafa142` pushed. Fresh MiniMax / Codex APPROVE, no required findings. Independent 65 focused / 47 regression / 339 full CI and all gates; conflict-bypass mutation failed acceptance/retry tests, byte-restored. Atomic persisted SQL state guard + same-Repo enqueue preserve identity/source/metadata and rollback on conflict/insertion failure. Shared-Sandbox caller test is not independent-connection concurrency proof; no stale blocking docs.
- **U9 complete / accepted in final round 2/2**, `feat/upload-u9-execution-status`, draft PR #54, stacked on U8 (`4735154`), fixes `330be89` pushed. Fresh MiniMax / Codex APPROVE after canonical safe-error projection + corrected crash runbook. Independent 30 focused tests, compile/format; projection-removal fails both new tests, byte-restored. Prior independent 353 CI; author updated 356 CI/codegen. Real named queue serial-consumer proof accepted within documented test-wrapper/before-preparation-hold limits (not production dispatch). Typed transient execution truth and guarded rare-crash operator procedure, no recovery loop. **Checkpoint C ACCEPTED**.
- **U10 complete / accepted in final round 2/2**, `feat/upload-u10-master-access`, draft PR #55, stacked on U9 (`d56f3a3`), empty-master fix `065958b` pushed. Fresh MiniMax / Codex APPROVE. Independent 76 focused/action tests, compile/format/strict Credo; size-bypass fails new empty-file regression, byte-restored. Prior independent 373 CI, author updated 374 CI. Typed ID-only ready access checks owned/readable nonempty file using opened handle, no decode/source/write; only available returns trusted path/safe filename/allowlisted media type. Private per-call root, no HTTP exposure yet.
- **U11 complete / accepted in final round 2/2**, `feat/upload-u11-download-route`, draft PR #56, stacked on U10 (`4a21300`), documentation fix `3d52d4c` pushed. Fresh MiniMax / Codex APPROVE; sole stale documentation claim corrected. Independent 32 focused / 388 full CI, compile/format/assets; hostile-query mutation caught, byte-restored. Thin ID-only browser download, safe headers and fixed 404/409/503, private per-call root. **Checkpoint D PASS** for generated domain acceptance/job/worker/preserved-master/exact-download bytes and ready leftovers/artwork-warning usability. No browser or representative-recording claim.
- **U12 COMPLETE per operator-directed final fix and supervisor verification; two formal reviews used**,  `feat/upload-u12-upload-form`, draft PR #57, stacked on U11 (`c7c7861`), fixes `f9f3299` pushed. Fresh MiniMax fix session resolved outcome/redisplay/reselection/field-error/global-test-config findings; private temp provisioning mostly fixed, including non-clobbering probes. Independent final checks: 50 focused / 418 full CI tests, clean test/default strict Credo, force compile/format/assets. Real Chrome DevTools fix evidence covers pending/field errors/reselection/narrow layout, servers stopped; no U14 full journey yet.
- **Final U12 boundary finding resolved** (`backend/lib/sound_shelf/upload_temp_dir.ex:71–79,171–175`): lexical app-root exclusion accepts the canonical real served `priv/static/assets` tree through Mix's `priv` symlink. Reviewer exclusively created a generated sentinel and proved provision returned `:ok` and endpoint-equivalent Plug.Static returned 200; only probe-owned artifacts removed. Normal private default was not exposed by this witness. Smallest remedy: also reject canonical resolved static root/descendants BEFORE creation, with regression proving no directory created. Full final evidence `scratch/u12-final-review.md`. Operator now explicitly directs fixing this finding, committing and advancing to U13 without a third U12 review. Canonical resolved static root/descendants now rejected before creation. Two real-static regressions red then green; full CI 420 passed. Supervisor independently reproduced refusal/no target creation while existing asset remains served, and verified 52 focused tests, compile/format/strict Credo exit 0. No third formal review; advancing to U13 as explicitly directed.
- **U13 COMPLETE after operator-directed final fixes, PubSub integration and supervisor verification**, branch `feat/upload-u13-live-detail` stacked on U12 `4ee3438`. Four source/test files; author reports 73 focused / 435 full tests, compile/format/assets/strict Credo/duplication/architecture checks clean. PhoenixTest covers real polling and retry guards with red/green mutation evidence. Real Chrome DevTools generated-fixture checks: live ready/download, keyboard retry conflict then queued, separate artwork warning, desktop/narrow layout, clean console/network. Browser used manual test Oban with explicit import, not automatic queue proof; owned server/root/IDs cleaned. U14 full journey/listening remains separate. Evidence `scratch/u13-implementation.md`. Independent 73 focused / 435 CI and other gates pass, but Required findings remain: duplicate retry events multiply poll chains; failed reads must show unavailable/stale rather than old execution truth or stopped work; pending branch needs a mutation-sensitive test; remove new lint suppression; restore deleted ready private-file-reference leak assertions. All five fixes now implemented: tracked token/timer, unavailable/recovery indication, deterministic pending guard/disabled/dispatch test, suppression removed and leak assertions restored. Five targeted mutations fail as expected; 77 focused / 439 CI pass with clean quality gates. Narrow real Chrome DevTools re-check covers unavailable/recovery and retry reset; owned resources cleaned. Evidence `scratch/u13-fix-evidence.md`. Final independent review confirms polling/pending/suppression/leak fixes and 77 focused / 439 CI plus all gates pass, but one R2 recovery boundary remains: successful retry discards its returned processing record; if follow-up read fails, old failed state cancels polling while UI falsely promises automatic reads and no diagnostic. Smallest fix: seed returned record before refresh, condition unavailable guidance on actual polling, hide absent-diagnostic claims while unavailable; add narrow success/read-failure/recovery and returned-status-error regressions. Full `scratch/u13-final-review.md`. Two-round limit reached. Operator explicitly directs fixing this finding and continuing: final patch now preserves the returned record, conditions unavailable guidance on actual polling and hides absent-diagnostic claims while unavailable. Two regressions plus mutation evidence; 79 focused / 441 CI and other gates pass; supervisor independently ran 39 detail tests, compile/format/strict Credo exit 0. Latest operator also requires PubSub: integrate notification-triggered refresh with backend reconciliation before U14, without a third formal U13 review. Fresh requested MiniMax session produced five partial source/test edits but stopped on provider 429 token-plan usage limit (automatic retries exhausted). Operator switched the resumed session to Luna. PubSub integration complete: native Ash notifications carry only audiobook ID; connected detail subscribes before reading, ignores other books, rereads backend truth and keeps idempotent processing reconciliation plus bounded notification-read recovery. Real-action/PhoenixTest coverage includes cross-client retry, stage/ready/artwork, missed notifications and recovery; removing publication fails seven tests. Author full CI 453 passed; supervisor independently verified 149 focused domain/web tests and compile/format/strict Credo exit 0. No new PubSub browser run; U14 supplies full journey. No third formal review.
- **U14 COMPLETE / APPROVE in final round 2/2; technical Checkpoint E passed**, branch `feat/upload-u14-browser-evidence`. Real automatic single-consumer Oban execution with browser closed/reopened, generated-media failure/manual retry, live ready/download and native playback proved; 453 full CI plus compile/assets pass. But authorized representative copy exhausted three attempts with loudness-verification failure, source safely retained: representative successful master/preservation/cleanup and human listening NOT established; M1/Checkpoint E not marked complete. Only own 3 records/4 jobs/paths/processes cleaned, ports 4123/4124 free. Evidence `scratch/u14-implementation.md`; private generated finished download retained for inspection. Independent review diagnosed native AAC encode overshoot: normalized pre-encode -16.08 LUFS/-2.00 dBTP becomes decoded -16.01 LUFS/-0.08 dBTP. Integrated loudness passes; true peak correctly fails <=-1 dBTP. Fix adequate measured pre-encode peak headroom, add generated high-crest regression and rerun authorized-copy automatic import/download/playback, without weakening encoded-output gates or adding another lossy encode. Documentation itself accurate; independent 453 CI/compile/assets/format/Credo and generated decode pass. Full `scratch/u14-review.md`. R1 now corrected with measured AAC-specific -4.125 dBTP pre-encode headroom; MP3 and encoded verification gates unchanged. Generated regression red at old target (`:true_peak_too_high`) and green at new target independently verified by supervisor. Authorized copy now succeeds on first real automatic job; ready master -16.36 LUFS/-1.14 dBTP, full decode/metadata/source cleanup/ID download identical bytes/browser playback pass, no subjective listening claim. Original and copy hashes independently unchanged. Supervisor canonical approved-partition CI: 454 passed, all gates clean. Process deviation: agent created/removed its own temporary CI database outside the approved partition; no development database involved per evidence, not accepted as canonical check; supervisor reran approved partition successfully. Final independent review APPROVE: R1 resolved, no remaining required changes; independently repeated real-codec red/green and approved-partition 454-test CI plus compile/assets/format/Credo exit 0. Technical U14/Checkpoint E satisfied, without subjective listening or universal AAC-success claims. Evidence `scratch/u14-fix-evidence.md` / `scratch/u14-final-review.md` (correct new regression selector is line 274, not 272). M3/HLS/L1 remain open.
- **C1 COMPLETE / APPROVE in final round 2/2**, branch `feat/upload-c1-cover-contract` stacked on U14 `57329b1`. Nullable bounded immutable cover URL, private relative book-owned cover path/result action, generated migration/snapshot and domain/database tests; no UI/fetch/DNS/job-argument changes and source kind remains upload-only. Author reports 194 focused / 463 full CI and codegen/compile/format/strict Credo/duplication/architecture checks passing; migration applied only in approved test partition. Independent 194 focused / 463 CI plus codegen/compile/format/Credo pass; no demonstrated production defect. Required tests must catch removing cover-result processing-only guard and opening cover-URL update allowlist, plus prove nonnil URL/path/warning survive failed→retry. Full `scratch/c1-review.md`. Both coverage fixes implemented in two test files, including failed/stale-ready rejection, changed-URL update rejection, nonnil cover fields surviving retry/one active job, and optional sibling-prefix/traversal boundaries. Removing processing guard fails both new tests; opening URL allowlist fails immutability test; source byte-restored. Author 199 focused / 468 CI and compile/format/Credo/codegen exit 0. Final independent review APPROVE: required lifecycle/immutability tests and optional path boundaries resolved; independent 199 focused / 468 CI and codegen/compile/format/strict Credo exit 0. Evidence `scratch/c1-final-review.md`. C2's concrete safe-fetch design approval and HLS feasibility approval remain separate STOP gates.
- **C2 COMPLETE under explicitly operator-approved personal-use Req scope**, branch `feat/upload-c2-safe-cover`. Operator explicitly rejected the complex Mint design and requested simple personal-hobby scope using Req. Standalone image-specific helper caps body/time/redirects, retains TLS defaults, validates basic JPEG/PNG structure and stores an exclusive private cover via existing Storage; no worker/UI integration or actual remote requests. Four source/test/doc files; author 476 CI plus 59 focused storage/cover tests, compile/format/strict Credo clean. Temp cleanup is allocation-scoped and never removes an unallocated or published file. Stronger old-spec connection-time SSRF/rebinding and complete bounded-decoder requirements are NOT satisfied or silently rewritten; actual limits documented in `backend/docs/local-media.md` and `scratch/c2-req-implementation.md`. Initial design consumed formal round 1; final review round 2 is exhausted. Independent 59 focused / 476 CI and gates pass, but production Req options incorrectly combine `finch` and `connect_options` (replace with top-level `pool_timeout`), timeout wording overstates a total bound, and redirect-body streaming-cap regression is missing. All three corrections now verified: supported nested Req `finch` options avoid both invalid mixed configuration and deprecated top-level pool timeout; adapter option construction/dispatch checked without network; nominal-budget wording corrected; oversized redirect test fails doubled-cap mutation and prevents next-hop request. Supervisor independently passed 60 focused tests, compile/format/strict Credo and approved-partition full CI (477 passed). No third formal review; helper remains unexposed and full old-spec C2 completion is not claimed. Evidence `scratch/c2-code-final-review.md`. Operator explicitly approved aligning requirements to this simpler design: root/backend specs, plan and cover design now distinguish the accepted Req limits from unchanged HLS safeguards. No claim of satisfying the superseded stronger cover contract. C3/C4 may proceed for operator-approved cover URLs; HLS/L1 remain unstarted. Task files remain while work is incomplete.
- **C3 COMPLETE after two reviews and supervisor-verified final corrections**, branch `feat/upload-c3-embed-cover` stacked on approved C2 `f3de8be`. Supplied-cover embedding uses stream-copy remux before publication after one audio encode; fetch/embed failures preserve verified audio/available artwork and downloaded cover with a separate warning. Published-master reruns reportedly verify/reuse without fetch/encode. Seven source/test/doc files; author reports 108 focused / 484 canonical CI plus compile/format/Credo/duplication/architecture checks pass, generated MP3/M4A replacement/fallback/tag/chapter/normalization/cleanup-order evidence. Independent 109 focused / 484 CI and gates pass, but four generated-media probes expose required fixes: saved successful cover becoming unavailable must not weaken final artwork verification; lost optional result write must not strand a valid replacement on published rerun; retained download must be referenced/reused after audio preparation failure; successful publication must retain its Prepared handle for targeted candidate cleanup. Full `scratch/c3-review.md`. All four fixes implemented in worker/test only: explicit unavailable expected cover, checked adjacent-cover recovery/no refetch or encode, download-reference persistence before preparation, and Prepared-handle cleanup. Four regressions fail against old worker and pass corrected; author 163 focused / 487 approved-partition CI and all quality gates pass. Evidence `scratch/c3-fix-evidence.md`. Final review confirms the original four regressions, 163 focused / 487 CI and clean gates, but finds refused warning persistence breaks legitimate verified artwork fallback, and lost early reference persistence plus audio failure still prevents download reuse. Full `scratch/c3-final-review.md`. Supervisor reported both to operator and directed the fixes without a third formal review. Current execution now carries its actual replacement/fallback outcome into verification; published reruns separately verify legitimate original-art fallback without weakening missing-cover rejection. Fresh retries recover checked adjacent downloads before Req. Both new regressions fail old worker/pass corrected; all six cover regressions pass. Supervisor inspected the worker diff, independently ran both new regressions (2 passed) and full approved-partition CI (489 passed, all gates exit 0). Evidence `scratch/c3-final-fix.md` / `scratch/c3-supervisor-final-ci.log`. C4 may proceed. No live remote image requests, UI or browser work; C4 remains unstarted.
- **C4 COMPLETE / APPROVE in review round 1/2**, branch `feat/upload-c4-cover-ui` stacked on C3 `c824fd2`. Optional cover URL validates before staging; accessible guidance/field errors and safe saved-cover availability/separate warning added without raw paths/errors. Author 494 CI plus compile/format/quality gates pass. Real Chrome DevTools generated-audio journey proves invalid-field focus/no rows or jobs before acceptance/pending disabled/failed `.invalid` cover fetch with ready audio and HTTP 200 download, 390px/1440px no overflow and clean console. Saved-cover success presentation is PhoenixTest only; no successful live cover fetch claimed. Owned harness rows/jobs/paths/processes cleaned, port 4123 free; evidence `scratch/c4-implementation.md`. Independent review APPROVE: 73 focused / 494 CI, compile/format/assets/Credo/duplication/architecture exit 0; HTTPS-validation mutation fails as expected and source byte-restored. No required findings. Cover M3 technical scope is complete under the operator-approved personal-use policy; successful live remote-cover fetching is not claimed. HLS gate remains independent.
- **L1 upload/cover slice COMPLETE / APPROVE in final round 2/2**, branch `feat/upload-l1-live-library` stacked on C4 `ed17a1e`. Native Ash calculation batches newest active Oban statuses for the actual visible Cinder page (max 50), preserves pagination/URL guards, refreshes via ID-only create/update PubSub plus one 15-second reconciliation timer. Separate cover presentation; no per-row job query or catalogue redesign. Author 89 focused / 497 canonical CI and assets/quality gates pass; query telemetry asserts one bounded batch. Real browser proves generated upload appears queued in an already-open library without reload, reconnect/empty page-two navigation, 390px/1440px layout and clean console; manual test Oban means no processing browser journey claimed. Owned row/job/files/process cleaned, port 4123 free. Evidence `scratch/l1-implementation.md`. Independent 89 focused / 497 CI plus compile/format/assets/Credo pass. Required: restore zero-Oban-query short-circuit for ready/failed single-book detail status; strengthen actual Cinder page-two telemetry regression to assert returned job IDs/count exclude outside-page and terminal rows (all-library-query mutation currently survives). Production batch is correctly scoped; no redesign requested. Full `scratch/l1-review.md`. Both fixes implemented: single-book terminal guard and zero-job-query assertions; actual PhoenixTest page-two query-result assertion with terminal/off-page active fixtures. Guard removal fails both terminal tests; all-library predicate mutation returns 21 jobs instead of one and fails. Source byte-restored; author 89 focused / 497 CI and compile/format/assets/Credo pass. Evidence `scratch/l1-fix-evidence.md`. Final independent review APPROVE: both required findings closed; independently repeated mutations fail exactly the two terminal-query assertions and page-two returned-ID assertion. Restored code passes 89 focused / 497 CI and compile/format/assets/strict Credo (all exit 0). Evidence `scratch/l1-final-review.md`. Existing upload/cover slice complete; no whole-initiative or HLS completion claim. HLS-specific journeys remain deferred until H3.
- Operator-authorized representative M4A copy/hash remains private in git-ignored `scratch/authorized-media/` for U14; original untouched and no personal path/content committed.
- **P1 tag mapping approved by operator**: title→title, author→artist, series→album, source URL→comment (form fields → embedded audio fields). Explicit approval received during U3 review. Source URL remains metadata only, never a fetch target; supported other source tags are preserved.
- H1–H3 remain blocked on the separate HLS feasibility operator go and verified producer interface; cover approval does not authorize HLS acquisition. L1's upload/cover portion is complete and review-approved; HLS-specific journeys remain pending H3. Checkboxes mean verified and review-accepted (or explicitly recorded supervisor verification after the review cap), not merely coded.
- Supervisor owns task status, branches, commits and pushes. Agents must not advance to another task or modify these status files.
- **Operator review cap (from U4 onward): at most two review rounds per task** — initial review plus one re-review. Fix required findings before advancing; if a blocker cannot be resolved within that cap, report it to the operator instead of starting a third round or silently advancing.
- No operator/dev database migration is authorized by test commands. Use only the isolated partition below; report existing-row concerns before applying constraints elsewhere.
- Final stacked cleanup branch will remove `tasks/plan.md` and `tasks/todo.md` only after all work is completed; blocked follow-ups must not be erased.

## Commands and working rules

Run proposed implementation checks from `backend/` with `MIX_TEST_PARTITION=_upload_cEWbsB` (unique DB `sound_shelf_test_upload_cEWbsB`). The existing `mix test` alias runs `ash.setup`; do not use `mix setup`, reset/drop databases, or change local services as a shortcut. Planning has run none of these commands.

For every implementation task: add the smallest failing test, implement, run its focused command, review the diff, and retain existing quality gates. Read installed dependency APIs before using them; no dependencies need adding. Async media tests retain per-call roots/options and generated fixtures. Database/worker tests use SQL Sandbox and Oban `testing: :manual`; explicitly allow child processes when necessary. Keep real-queue tests exclusive and narrowly scoped, with messages/controlled release rather than sleeps. Generated migration/snapshot companions are listed but not counted as independent hand-authored primary files when estimating scope.

At checkpoints also run `mix compile --warnings-as-errors`. At the browser-core checkpoint run `mix assets.build` and `MIX_TEST_PARTITION=_upload_cEWbsB mix ci`. Do not claim a manual-mode drain proves actual queue concurrency, or that PhoenixTest executes browser JavaScript.

## U1 — Keep durable source through ready and expose guarded internal updates

**Dependencies:** none. **Scope:** medium, ~5 primary files plus generated snapshot.

**Likely files:** `lib/sound_shelf/library/audiobook.ex`, `lib/sound_shelf/library.ex`, `test/sound_shelf/library/audiobook_test.exs`, `test/sound_shelf/library/audiobook_database_test.exs`, one forward `priv/repo/migrations/*_durable_upload_lifecycle.exs`; generated `priv/resource_snapshots/repo/audiobooks/*.json`.

- [x] Change `mark_ready` to retain `upload_path`, set the trusted master reference, clear activity and previous audio error. Add private atomic `clear_upload_source` (persisted ready-only) and `record_attempt_error` (persisted processing-only, safe bounded error, clear activity), exposed only through internal domain code interfaces.
- [x] Tests prove ready can retain or clear its upload reference, processing/failed cannot clear it, stale activity/error/lifecycle calls cannot downgrade ready, and metadata/directory remain immutable. Update the existing test that incorrectly expects `mark_ready` to clear the source; preserve its transition coverage.
- [x] Generate/review a forward migration for upload-path canonicality and state/acquisition-kind/activity allowed-value checks; preserve the six existing checks and unique references. Keep acquisition kind upload-only. Preserve existing rows, with no enqueue, owner adoption or file movement; inspect pre-existing data before applying checks to an operator DB.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf/library/audiobook_test.exs test/sound_shelf/library/audiobook_database_test.exs`. Review generated SQL/snapshot; exercise forward migration through this isolated test setup, not by editing old migration files. If a new ready-only atomic validator cannot be expressed with built-ins, split that tiny validator addition rather than disabling atomic action requirements.

## U2 — Publish and resolve one owned master without clobbering

**Dependencies:** U1 contracts. **Scope:** small, 2 primary files.

**Likely files:** `lib/sound_shelf/storage.ex`, `test/sound_shelf/storage_test.exs`.

- [x] Add narrowly named technical helpers for deterministic sanitized master naming, owned candidate/master resolution, exclusive hard-link publication and cleanup of the known successful candidate attempt. Reuse existing ownership/name/cleanup code rather than a new catalogue or arbitrary path API. The original title determines basename; reserved directory/collision suffix remains unchanged.
- [x] Validate book marker/identity, ancestry, generated candidate shape, codec-derived extension, regular owned file, private permissions, and checked chmod/file-sync/close/directory-sync. `File.ln` must fail on an existing destination; never fall back to overwriting rename or copy-to-public-name. Return a distinguishable existing-master outcome for caller verification. Keep a linked master after a late sync error for a future verified rerun.
- [x] Focused tests cover MP3/M4A final names, readable Unicode/sanitized title, stable collision directory, absent/existing destination, late publication failure, and representative cross-book/traversal/symlink refusal. Cleanup touches only the known candidate/link and empty attempt, preserving source/marker/unexpected files.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf/storage_test.exs`. Check hard-link support on the intended local filesystem during implementation; unsupported filesystems return a safe failure. Existing Storage safety tests remain the broader boundary coverage.

## U3 — Reuse full media verification on a previously published master

**Dependencies:** U2. **Scope:** small, 2–3 primary files.

**Likely files:** `lib/sound_shelf/media.ex`, `test/sound_shelf/media/master_test.exs`; extend `test/support/media_fixtures.ex` only if a missing fixture is necessary.

- [x] Expose one narrow published-master verification operation that resolves the owned master/source, uses a freshly measured retained-source duration/layout baseline, and shares the current strict decode, codec/container/layout, title/author, loudness/peak and decoded-duration checks. No allocation/encode, relaxed gate or serialized verification catalogue. Continue restricting all media reads to the existing local protocols/demuxers and finite budgets.
- [x] Add one trusted per-call before-verification callback to `prepare_source` so the worker can invoke `record_activity(:verifying)` immediately before the real check. A failed callback cleans the candidate and retains input. Do not turn callbacks into a stage registry or accept them from clients/job args.
- [x] Real fixtures prove a valid published MP3/M4A is reusable with zero encoder invocations; a corrupt, shortened or wrongly tagged existing master fails a shared verification gate and remains untouched. Keep current preparation success/failure tests and retain their input-preservation assertions.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf/media/master_test.exs test/sound_shelf/media/probe_test.exs test/sound_shelf/storage_test.exs`. Reuse existing invocation capture/fixtures rather than building another test runner.

### Checkpoint A — Publication/reuse boundary

- [x] Existing staging/preparation still pass; no shared-boundary rebuild or format expansion.
- [x] Prepared candidates are private, only verified candidates reach a non-clobbering published name, and rerun verification does not encode.
- [x] U1–U3 tests and compile pass as private generated-fixture foundations, not authorization for destructive real-input cleanup or a usable upload release. Proceed to P1–P3b before job integration.

## Existing-input preservation prerequisite inside M1

Execute these small existing tasks now, before U4–U6b. U1–U3 can prove private plain-audio preparation/publication on generated fixtures, but do not enable successful real-upload source deletion or a usable-upload release. No retain-originals-until-later mode or retention model is selected; that alternative would require explicit operator approval.

### P1 — Embed optional approved metadata and preserve supported tags

**Dependencies:** Checkpoint A. **Scope:** small/medium, 3–4 files: `media.ex`, `media/master_test.exs`, `docs/local-media.md`; extend `support/media_fixtures.ex` only as needed.

- [x] Extend the exact metadata contract for optional series/source-details tags; confirm proposed series→album/source URL→comment mapping before worker cleanup is enabled. Explicitly preserve supported existing tags while entered title/author and supplied values win. Verify a concrete source tag not overridden by approved input, rather than only checking entered tags. Keep library metadata immutable; no new tag tables/editing.
- [x] Reuse `MediaFixtures.decorated` with a measurable-audio variant/option that preserves existing short-fixture defaults. Generated MP3/M4A tests compare supported source tags to the prepared candidate, exercise supplied optional metadata and title/author precedence, and retain source-compatible container/layout, normalization and one lossy audio encode.
- [x] Extend the U3 rerun verifier with the same supported-tag checks and document tested mappings. Do not claim all current global tags are stripped: FFmpeg may preserve some by default, and no experiment has been run for this plan. Worker metadata handoff/integration is tested in U6 after these technical prerequisites.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf/media/master_test.exs test/sound_shelf/media/probe_test.exs`.

### P2 — Preserve and verify available chapters

**Dependencies:** P1. **Scope:** small, 3–4 files: `media.ex`, `media/master_test.exs`, `support/media_fixtures.ex`, `docs/local-media.md`.

- [x] Explicit chapter mapping preserves supported existing chapter times/titles. Use P1's measurable decorated MP3/M4A fixtures and compare source and candidate chapters, plausible order/duration and supported titles. No chapter table or segment-derived chapters.
- [x] Extend the shared published-master rerun verifier to check the same supported chapter preservation; a supported chapter-loss mismatch must fail before ready/source cleanup. Verify decoded audio, source-compatible container, title/author precedence and normalization still pass without another lossy audio encode.
- [x] Document observed support, not universal chapter portability. If a concrete required preservation case cannot be supported, flag that policy question before automatic original deletion, not after a warning-only usable release.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf/media/master_test.exs test/sound_shelf/media/probe_test.exs`.

### P3a — Persist a separate practical artwork warning

**Dependencies:** P2. **Scope:** medium, ~5 primary files plus snapshot: `audiobook.ex`, `library.ex`, forward migration, `audiobook_test.exs`, `audiobook_database_test.exs`.

- [x] Add only minimal nullable `cover_error` and a trusted warning action whose guard permits recording best-effort existing-artwork outcome while processing; ready clears only audio error, not cover warning. No cover-file resource, remote cover URL or ready whole-import retry.
- [x] Update database/action tests that currently assert no artwork fields; keep source/lifecycle guards and immutable approved metadata. Test that an artwork warning can remain separate from ready audio success.
- [x] Generate/review forward migration/snapshot and run isolated library tests. This is the small existing-artwork warning prerequisite, not a new retention/state model.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf/library/audiobook_test.exs test/sound_shelf/library/audiobook_database_test.exs`.

### P3b — Preserve and verify practical existing attached artwork

**Dependencies:** P3a. **Scope:** small/medium, 3–4 files: `media.ex`, `media/master_test.exs`, `docs/local-media.md`; extend `support/media_fixtures.ex` only if required.

- [x] Explicitly map practical supported attached image streams into the candidate and copy the supported image without another audio encode. Current `encode_arguments` maps only `0:a:0`, so relying on that code cannot preserve attached artwork. Use the existing generated JPEG/decorated MP3/M4A fixture path, not a universal image/codec matrix.
- [x] Candidate and shared published-master verification compare supported artwork presence/disposition and fixture identity (e.g. matching extracted copied-image payload), alongside P1/P2 tag/chapter checks, title/author precedence, source-compatible audio/container, normalization and exactly one lossy audio encode. A missing/mismatched supported image is verification failure: keep source, do not mark ready or clean it. Include one deliberately dropped-image regression case.
- [x] A genuine practical unsupported-artwork case returns a separate safe warning with usable verified audio, under the spec's best-effort artwork policy; U6 persists it through P3a without whole-audio retry. Distinguish this from unimplemented ordinary supported-image preservation. If a new preservation policy is needed, stop for the operator rather than silently adopting source deletion or an originals-retention alternative.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf/media/master_test.exs test/sound_shelf/media/probe_test.exs`. No claim of observed artwork/chapter/tag survival is made until implementation runs these checks.

### Checkpoint P — Preservation before any successful original cleanup

- [x] P1 → P2 → P3a → P3b pass for generated decorated MP3/M4A with supported source tags, chapters and attached artwork; shared candidate/rerun verification enforces those same supported expectations.
- [x] Only after this prerequisite may U6 implement automatic original cleanup, U6b make imports runnable and U12 expose real-upload approval. U6 must additionally prove the final published master passes preservation checks while the original still exists, then prove successful checked original deletion.
- [x] Focused media/library tests and compile pass. Keep title/author precedence, compatible container/layout, normalization, one lossy audio encode and practical unsupported-artwork warnings. No retention flag, cleanup subsystem or remote cover fetch is required.

## U4 — Initialize the already-installed Oban dependency

**Dependencies:** Checkpoint P. **Scope:** medium, 5 primary files.

**Likely files:** one `priv/repo/migrations/*_add_oban.exs`, `config/config.exs`, `config/test.exs`, `lib/sound_shelf/application.ex`, `test/sound_shelf/library/oban_config_test.exs`.

- [x] Add the version-appropriate Oban migration on `SoundShelf.Repo` and supervise Oban after Repo. Configure one `imports: 1` consumer and ordinary scheduler/backoff facilities. No dependency/lockfile change or Pro/distributed-lock dependency.
- [x] Configure tests as manual (not inline), standard bounded rescue for long jobs (proposed Lifeline 24 hours, not one-hour default), and document the single-consuming-node assumption. Do not add app-level recovery/cleanup polling or unrelated scheduled jobs.
- [x] Config/migration tests prove expected queue/repo/test settings and actual Oban tables. A no-media job insertion smoke test stays unexecuted until explicitly drained.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf/library/oban_config_test.exs`; `mix compile --warnings-as-errors`. Check the installed 2.24.2 migration/service API, not obsolete plural/plugin snippets.

## U5 — Accept the trusted staged reservation identity

**Dependencies:** U4. **Scope:** medium, 5 primary files.

**Likely files:** `lib/sound_shelf/library/audiobook.ex`, new `lib/sound_shelf/library/audiobook/changes/accept_staged_upload.ex`, `test/support/generator.ex`, `test/sound_shelf/library/audiobook_test.exs`, new `test/sound_shelf/library/upload_acceptance_test.exs`.

- [x] Tighten regular `accept_upload` to approved ordinary metadata plus a private exact-shaped staged reference. Copy Storage's UUIDv7/directory/source into ID/`storage_directory`/existing `upload_path`; reject ordinary ID/path/state/activity/master/error/kind inputs. Metadata validation precedes caller staging, and authoritative Ash validation still applies at acceptance. Adapt the real-action Ash generator to private synthetic references; do not require FFmpeg for read-only library fixtures.
- [x] Keep this foundation unexposed to new HTTP/UI callers until U6b. It changes the trusted source contract but does not enqueue an undefined worker; U6 implements the real worker before U6b enables durable acceptance. Do not add a placeholder worker or framework just to satisfy compilation.
- [x] Attach outside-transaction rejection cleanup using existing checked source/reservation deletion. No cleanup on committed/existing accepted identity; unknown DB outcome/read failure retains source and returns uncertain acceptance. Test successful trusted staging+record creation after original upload removal, privileged/invalid input rejection, record rollback, duplicate accepted ID preservation and refused cleanup logging. Atomic job-insertion coverage follows in U6b.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf/library/upload_acceptance_test.exs test/sound_shelf/library/audiobook_test.exs test/sound_shelf/library/generator_test.exs test/sound_shelf_web/live/audiobook_live`. Use controlled transaction failures, not production toggles or disabled checks. If pre-validation errors bypass an Ash cleanup hook in this version, keep one explicit trusted caller cleanup path for those errors and prove it; do not hide this behind a service framework.

## U6 — Run a complete upload in one worker

**Dependencies:** U5, U2–U3 and Checkpoint P (P1/P2/P3a/P3b); preservation must already be implemented. **Scope:** small/medium, 2–3 primary files.

**Likely files:** new `lib/sound_shelf/library/import_worker.ex`, new `test/sound_shelf/library/import_worker_test.exs`; extend existing fixture support only if required.

- [x] Implement the linear worker described in plan.md: reload by ID; ready duplicate → checked master resolution/pending cleanup only (retain source if master is unavailable); failed → no processing; processing → preservation-verify/reuse existing expected master first, else prepare existing upload source with P1–P3, verify supported source content, publish, `mark_ready`, then checked best-effort cleanup. Metadata/directory/identity do not change. Set finite configurable whole-worker timeout (proposed 20 hours) without passing settings or source paths in job args.
- [x] Pass saved optional metadata into preparation/rerun checks; feed actual activity and P3b practical artwork warnings through short Ash actions. Keep source on any pre-ready failure, including supported-content verification or ready-update failure. After preservation verification → publication → ready, checked source/candidate cleanup and source-clear failures warn and return job success, never another audio encode. Confirm owned-already-absent before clearing the reference.
- [x] Real worker tests use the measurable decorated/generated MP3/M4A fixtures: at a narrow trusted cleanup test seam (never job args), inspect the final master while the original still exists and assert supported existing tag/chapter/attached-image identity survives, title/author precedence, compatible container/layout, normalization/decode and one lossy audio encode; only then assert checked deletion and reference clearing. Repeat final-master preservation on the after-publication/failed-ready-update rerun with no new encode. A deliberately stripped supported image/chapter/tag fails verification and retains source. Keep focused plain-audio, request-independent input, invalid existing master, cleanup/clear-failure ready+success and ready-rerun-after-deletion cases. A practical unsupported-artwork warning is separate from audio success and does not trigger another encode.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf/library/import_worker_test.exs test/sound_shelf/library/upload_acceptance_test.exs`. Use existing per-call technical test seams; no generic processing coordinator/service or mocked-only media success proof.

## U6b — Make acceptance transactionally runnable

**Dependencies:** U6. **Scope:** small/medium, 3–4 primary files.

**Likely files:** `lib/sound_shelf/library/audiobook.ex`, `lib/sound_shelf/library/audiobook/changes/accept_staged_upload.ex`, `test/sound_shelf/library/upload_acceptance_test.exs`; adjust `import_worker_test.exs` only for real acceptance/job integration.

- [x] Install action-owned `after_action` enqueueing with the same Repo/transaction, args only `audiobook_id`, worker defaults of three total attempts, and active-ID uniqueness/conflict detection. Explicitly keep creation transactional; do not enqueue after transaction or use a generic service wrapper.
- [x] Tests prove record and runnable job commit together, job-insertion failure rolls the record back, record failure creates no job, and a worker sees a committed source/record rather than half an acceptance. Known rejection uses U5 cleanup; uncertainty preserves source and is never automatically replayed.
- [x] Add a real staged MP3/M4A acceptance-to-worker integration assertion. No new UI is exposed until this durable boundary passes; synthetic read-only fixtures can leave jobs unexecuted in manual test mode.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf/library/upload_acceptance_test.exs test/sound_shelf/library/import_worker_test.exs test/sound_shelf/library/generator_test.exs test/sound_shelf_web/live/audiobook_live`.

### Checkpoint B — First working durable domain upload

- [x] Checkpoint P passed before the worker/transactional acceptance was enabled. A trusted decorated/generated local file can stage → commit row/job → run → preservation-verified owned ready master → checked source cleanup; no browser is needed after acceptance.
- [x] A committed master can survive a failed ready update and be preservation-validated/reused on rerun before deletion, with no new encode. Missing supported artwork/tags/chapters cannot be treated as a completed master; no overwrite/adoption of arbitrary output.
- [x] Compile/focused tests pass. Stop here to simplify before adding UI or optional media features.

## U7 — Persist actual automatic-retry/exhaustion outcomes

**Dependencies:** Checkpoint B. **Scope:** small, 3–4 primary files.

**Likely files:** new `lib/sound_shelf/library/import_job_events.ex`, `lib/sound_shelf/application.ex`, new `test/sound_shelf/library/import_job_events_test.exs`; adjust `import_worker.ex` only to sanitize ordinary unexpected errors.

- [x] Attach one synchronous handler for this worker/queue's Oban exception events. After recorded retryable failure call processing-only `record_attempt_error`; after terminal `:discard` call guarded `mark_failed`. Distinguish telemetry `:discard` from persisted job `discarded`; handle ordinary Oban timeout/exception exhaustion as well as safe error tuples. No scans, timer or extra resource.
- [x] Persist/render only fixed allowlisted safe error codes/messages; raw exception/command output/path/metadata never becomes a diagnostic. Persistence failure logs a bounded warning and leaves a documented operator-attention case. Late callbacks cannot downgrade ready.
- [x] Controlled real engine/helper tests exercise initial + two automatic failures, processing/retry-wait before exhaustion, failed after exhaustion, successful later attempt, and final timeout/exception mapping. Assert `max_attempts == 3`; do not claim `perform_job` alone proves persisted scheduling/events. A failure during post-ready cleanup remains a successful job and emits no audio-failure lifecycle update.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf/library/import_job_events_test.exs test/sound_shelf/library/import_worker_test.exs`. Consult installed drain/telemetry behavior; force only test-owned scheduled timestamps if needed rather than waiting through production backoff.

## U8 — Guard manual retry and enqueue it atomically

**Dependencies:** U7. **Scope:** small/medium, 3–4 primary files.

**Likely files:** `lib/sound_shelf/library/audiobook.ex`, existing `changes/accept_staged_upload.ex` or a small `changes/enqueue_import.ex` extracted only for genuine shared enqueue logic, `test/sound_shelf/library/upload_retry_test.exs`; update `audiobook_test.exs` for job assertions if needed.

- [x] Attach an atomic-compatible `after_action` enqueue hook to failed → processing retry. Reuse the state machine's persisted-state guard and the same job args/queue/attempt defaults. Do not disable atomicity or expose raw Oban job retry to clients.
- [x] Active-job conflict, including `conflict?`, rolls state/error changes back. A successful deliberate retry gets a fresh three-attempt job, preserves source/book/directory/metadata, and clears prior audio error/activity. Only failed items can retry.
- [x] Tests cover retry success, job-insertion rollback, active-job conflict, two concurrent callers with one accepted transition/job, stale ready/processing rejection, and completing a retained-source retry. Use proper Sandbox allowances; include persisted DB state/job assertions rather than only comparing stale structs.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf/library/upload_retry_test.exs test/sound_shelf/library/audiobook_test.exs`.

## U9 — Read execution truth without a new job model

**Dependencies:** U8. **Scope:** medium, 4–5 primary files.

**Likely files:** `lib/sound_shelf/library/audiobook.ex`, `lib/sound_shelf/library.ex`, new `lib/sound_shelf/library/audiobook/actions/execution_status.ex`, new `test/sound_shelf/library/execution_status_test.exs`, new `test/sound_shelf/library/import_queue_test.exs`.

- [x] Add one typed read-only generic action querying Oban jobs by audiobook ID/worker/queue and returning transient queued/running/retry-wait/not-running status with safe activity/error information. Terminal resource state wins, active work wins over historical jobs, missing/pruned history is tolerated. No persisted queue states or activity-as-liveness shortcut.
- [x] Status tests cover queued, executing+activity, scheduled automatic retry, terminal states, stale activity with no active job and pruned job history. Do not expose raw job args/errors or a job FK/catalogue.
- [x] One narrowly isolated real-queue test accepts two test uploads, uses controlled messages to hold/release the first execution, and proves only one preparation runs and the second remains queued. Then both complete. Use one named queue consumer at limit one, Sandbox access and explicit cleanup; a manual sequential drain/config assertion alone is not this proof.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf/library/execution_status_test.exs test/sound_shelf/library/import_queue_test.exs`.

### Checkpoint C — Failure/retry truth

- [x] Three automatic attempts, transactional manual retry, serial execution and stale-activity presentation are proved by focused DB/job tests.
- [x] Source survives failures; ready never becomes an audio failure because cleanup fails.
- [x] Compile passes; identify any remaining rare-crash limitation for the operator runbook instead of adding a recovery subsystem.

## U10 — Resolve a ready master through an Ash access operation

**Dependencies:** Checkpoint C. **Scope:** medium, 4 primary files.

**Likely files:** `lib/sound_shelf/library/audiobook.ex`, `lib/sound_shelf/library.ex`, new `lib/sound_shelf/library/audiobook/actions/master_download.ex`, new `test/sound_shelf/library/master_download_test.exs`.

- [x] Add a small typed action taking only audiobook ID, reading the record, distinguishing not-found/non-ready/unavailable, and calling Storage's checked owned-master resolution. It performs no write or long decode; return technical absolute file information only to trusted server code, never an exposed JSON response.
- [x] Tests prove ready resolves the same owned master that was published; malformed/unknown ID, processing/failed, missing/unreadable file, foreign marker and symlink master cannot resolve to a successful download. Leftover source or a practical existing-artwork warning does not make ready unusable.
- [x] There is no client-selected path, filename/root override, query-based file access, or static storage mount. Centralize access behavior so the view never reimplements filesystem handling.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf/library/master_download_test.exs`.

## U11 — Serve ID-only downloads

**Dependencies:** U10. **Scope:** small, 3 primary files.

**Likely files:** new `lib/sound_shelf_web/controllers/audiobook_download_controller.ex`, `lib/sound_shelf_web/router.ex`, new `test/sound_shelf_web/controllers/audiobook_download_controller_test.exs`.

- [x] Add `GET /audiobooks/:id/download` in the existing protected browser pipeline. The thin controller consumes U10 and uses Phoenix file download, safe bounded attachment filename and the backend allowlist's correct media type.
- [x] Response tests assert correct MP3/M4A bytes/headers; unknown or malformed ID 404, non-ready 409, missing/unreadable ready file actionable 503 (no successful empty/partial response). A hostile `path` query cannot alter the selected file, and neither errors nor headers leak absolute paths/raw diagnostics.
- [x] Keep existing library/detail routes, secure headers, CSRF/session setup and not-found behavior. No custom HTTP upload API, accounts or reverse-proxy changes.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf_web/controllers/audiobook_download_controller_test.exs`; `mix compile --warnings-as-errors`.

### Checkpoint D — Exportable durable master

- [x] Domain upload → job → verified published master → ID download works with real generated fixtures.
- [x] Download remains usable with cleanup leftovers; requests cannot select paths or unfinished candidates.
- [x] Existing-input preservation Checkpoint P and final-master-before-original-deletion evidence are required. Full UI, HLS API and remote supplied covers are not required.

## U12 — Explicit single-file upload approval

**Dependencies:** Checkpoint D, including Checkpoint P and U6 final-master-before-original-deletion evidence. **Scope:** medium, 4 primary files.

**Likely files:** new `lib/sound_shelf_web/live/import_live/new.ex`, `lib/sound_shelf_web/router.ex`, `lib/sound_shelf_web/live/audiobook_live/index.ex`, new `test/sound_shelf_web/live/import_live/new_test.exs`.

- [x] Add `/imports/new` and library navigation, using existing components/Ash validations and one LiveView upload. Require title/author, allow series/source-details metadata, derive guidance/extensions from `UploadFormats.all`, max one entry and configured byte cap. Do not expose remote cover or playlist controls yet. Supported existing metadata/chapters/practical attached artwork must already be preserved and verified before source cleanup; document tested mappings and genuine practical limitations rather than using a warning to waive that prerequisite.
- [x] Only explicit submission consumes/stages via U5/U6b's trusted boundary, then calls `Library.accept_upload` with private reference; temporary Phoenix path never enters form params/job args. Disable and server-guard submission during acceptance, navigate only on committed acceptance, retain editable metadata/field errors on rejection, explain file reselection, and link uncertain acceptance to library without replay.
- [x] PhoenixTest covers selecting/transferring without enqueue, accepted MP3/M4A, missing/oversize/mismatched/unsupported file, invalid metadata/privileged input, pending/rejected/uncertain outcomes and escaped accessible errors. Keep CSRF/LiveView origin protections and test their rejection boundary without globally disabling endpoint checks.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf_web/live/import_live/new_test.exs test/sound_shelf_web/live/audiobook_live/index_test.exs`; `mix assets.build`. Real-browser acceptance-pending/JS behavior is verified in U14, not claimed by PhoenixTest.

## U13 — Minimal live detail, retry and download controls

**Dependencies:** U12, U8–U11. **Scope:** small/medium, 3–4 primary files.

**Likely files:** `lib/sound_shelf_web/live/audiobook_live/show.ex`, `lib/sound_shelf_web/components/audiobook_components.ex`, `test/sound_shelf_web/live/audiobook_live/show_test.exs`; update list component usage only if needed to preserve saved-state copy.

- [x] Per latest operator direction, PubSub notifications trigger detail refresh; book + U9 status remain backend truth, with connected 2-second reconciliation while processing and recovery after failed notification reads; reconnect reconstructs from backend truth and ready/failed stops polling. Show queued/preparing/verifying/retry-wait/attention labels honestly, fixed safe actionable audio errors, no percentages/ETA. Uploads do not fake an HLS acquiring stage.
- [x] Show P3a's existing-artwork warning separately from audio state; it never hides ready download or offers whole-audio retry. Failed-only retry calls domain action once while pending and displays concurrent/conflict errors; ready-only download links to U11. No post-acceptance metadata edit, ready retry, file resolution or duplicated lifecycle logic in the view. Keep library list saved-state/paginated; broader list live refresh is L1 follow-up.
- [x] PhoenixTest covers live ready/failed transitions, stale activity/no job, reconnect, retry conflict/double activation, separate practical artwork warning and download visibility. Preserve prior escaping, long-content styles and not-found/error classification tests; update only the old deliberately read-only copy/assertions that are now superseded. Use accessible labeled buttons and status announcements.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf_web/live/audiobook_live test/sound_shelf_web/live/import_live/new_test.exs`; `mix assets.build`.

## U14 — Verify and document the small browser core

**Dependencies:** U13. **Scope:** small, 2–3 primary files, plus secret-free evidence artifacts if useful.

**Likely files:** `docs/local-media.md`, `README.md`; optionally a focused `test/sound_shelf/library/upload_flow_test.exs` only if an end-to-end assertion is not already covered.

- [x] Run full checks in the unique partition. In a real browser, upload explicitly, close/reopen during execution, observe backend completion/live status, exercise ordinary failure/manual retry and download/play a finished master. Check keyboard/error focus, narrow+desktop layout, console and network failures. Use only generated or operator-authorized local recordings; no private URL/content. If a representative real recording is unavailable, record the missing listening/metadata/chapter evidence rather than claiming spec completion.
- [x] Document actual commands/versions/results, upload/job timeouts and limits, one-node queue policy, retained-source/cleanup semantics, and exact current supported behavior. Include the short targeted hard-crash procedure from plan.md: pause/inspect, confirm no worker/subprocess remains, standard Oban handling, guarded Ash failure/retry, never forge ready or remove unknown files. A source-clear failure needs checked deletion/absence before an internal clear action, not an encode.
- [x] Record M1 complete only when prerequisite P1–P3b, final-master preservation-before-original-deletion evidence and tests/browser evidence pass; explicitly leave remote supplied covers M3/HLS/L1 open. Do not edit specs, `docs/system-design.md`, extension, deployment or shared quality gates to make a partial capability appear complete.

**Verification:** `mix compile --warnings-as-errors`; `mix assets.build`; `MIX_TEST_PARTITION=_upload_cEWbsB mix ci`. Real-browser Chrome DevTools verification and authorized listening/download inspection are separate evidence. Review these results and the diff with the operator/supervisor before implementation completion/merge; this plan itself authorizes no commit.

### Checkpoint E — Usable durable-upload core

- [x] Upload → independent serial worker → preservation-verified owned master → detail/download is usable; supported existing tags/chapters/artwork survive before the successful original is deleted.
- [x] Normal failure, bounded automatic/manual retry, published-master rerun and cleanup-failure behavior have focused evidence.
- [x] P1–P3b are completed prerequisites, not post-cleanup follow-ups. Remote supplied-cover M3 and HLS/live-list gaps remain visible, not silently counted as full B1–B10/W1–W7 completion.

## Required later milestones, after the preservation-aware working core

Remote supplied covers, HLS and remaining live-library work stay outside M1. P1/P2/P3 above are already prerequisites inside M1, not deferred requirements. Each later slice stays at roughly ≤5 primary files; do not expand the worker into a framework.

### C1 — Add the minimal supplied-cover persistence contract

**Dependencies:** Checkpoint E (which already includes P3b). **Scope:** medium, ~5 files plus snapshot: `audiobook.ex`, `library.ex`, forward migration, `audiobook_test.exs`, `audiobook_database_test.exs`.

- [x] Add immutable optional cover URL (bounded length), relative cover path and private cover-result action; reuse `cover_error`. No remote fetch in transaction and no separate table.
- [x] Migration/action tests enforce private result paths, immutable approved URL, ready-warning semantics, and source-specific constraints remaining upload-only until HLS integration.
- [x] Run isolated library tests. Do not expose UI input before C2–C3 work.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf/library`.

### C2 — Fetch and store bounded safe cover content

**Dependencies:** C1 plus operator approval of a concrete safe remote-cover fetch approach; no HLS transport is assumed available or approved. **Scope:** small/medium, ≤5 files: a small cover fetch module/test, `storage.ex`/`storage_test.exs`, `docs/local-media.md`.

- [x] Per explicit operator approval, use the small Req personal-use profile: normal TLS verification, HTTPS/credential/obvious private-literal checks per hop, at most three redirects, 10 MiB accumulated body cap, finite phase timeouts/nominal between-hop budget, basic JPEG/PNG checks and checked private storage. Document ordinary-DNS and decoder-memory limits without claiming connection pinning or hardened decoding.
- [x] Tests use Req.Test/generated images for accepted basic validation, blocked literal/redirect cases, streaming limits, timeouts, safe errors and storage ownership/no-clobber. Preserve normal TLS settings; no actual private/remote-service contact. Do not claim omitted DNS-rebinding or hardened-decoder tests as passed.
- [x] Operator explicitly approved the simpler Req design and corresponding cover-only requirements change after disclosure of residual risks. Safe helper errors remain separate from audio success; C3 integrates them. No universal fetch/decoder framework. HLS remains FFmpeg-first with its independent STOP gate and unchanged connection policy; no shared transport/fallback is selected.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf/media/cover_test.exs test/sound_shelf/storage_test.exs` (adjust path to actual minimal cover module).

### C3 — Embed supplied covers without another audio encode

**Dependencies:** C2. **Scope:** medium, ≤5 files: `media.ex`, `import_worker.ex`, corresponding media/worker tests, `docs/local-media.md`.

- [x] Successfully embedded supplied image replaces existing artwork; use the same encode or stream-copy remux. Verify final candidate after remux and before publication; no second lossy encode, no new stage jobs.
- [x] Download/embed failure retains usable verified audio, existing artwork where practical, and any valid downloaded image. Persist separate warning/cover reference and return audio job success; retry does not refetch/re-encode a published ready master.
- [x] Tests prove replacement, bounded failure fallback, retained cover, audio decode/tags/chapters/normalization, one encode and published-master reuse. Record observed limits rather than claim all image/container permutations.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf/media/master_test.exs test/sound_shelf/library/import_worker_test.exs`.

### C4 — Expose cover input/warnings after support exists

**Dependencies:** C3. **Scope:** small/medium, ≤5 files: upload form/detail, their PhoenixTest files, shared audiobook component if needed.

- [x] Add cover URL field before approval and extend M1's existing separate artwork-warning presentation for supplied-cover results/available artwork after processing. A warning never changes ready/download or offers whole-audio retry.
- [x] PhoenixTest/browser checks cover failed image input/fetch/embed with usable audio and accessible separate warning. Preserve CSRF/escaping and file-selection semantics.
- [x] Run focused web tests, assets, full isolated `mix ci` and a real-browser cover journey; only now assess B5/W6 cover completion.

**Verification:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf_web/live/import_live/new_test.exs test/sound_shelf_web/live/audiobook_live/show_test.exs`; `mix assets.build`; `MIX_TEST_PARTITION=_upload_cEWbsB mix ci`; real-browser cover journey.

### H1–H3 — Coordinated HLS persistence/worker/exposure (not standalone acquisition work)

**Dependencies:** durable-upload Checkpoint E (including P1–P3b), the HLS FFmpeg-first feasibility operator go, **and** subsequently authorized standalone acquisition verified. No custom fetcher/parser/Mint fallback is selected. Shared Storage/Media edits remain coordinated; no DB work belongs to the standalone producer.

- [ ] **H1:** agree actual producer result, then add playlist/acquisition kind and source-specific retention constraints through this track's resource/actions/migration/tests (~5 primary files plus snapshot). Add transactional HLS acceptance with only approved input; no speculative earlier schema. Neutralize `upload_path` to a shared source field only here if that is the smallest concrete schema. Subdivide acceptance hook changes if over five files. Verify atomic record/job acceptance and unchanged upload behavior with focused library tests.
- [ ] **H2:** branch the existing worker on source kind, acquiring a completed owned recording only when needed, then call the same preparation/publication. Verify existing master **before** reacquisition. HLS input/source replacement and partial-acquisition cleanup differ from retained-upload retry; define them from the actual producer, not an invented checkpoint model. Keep producer DB-free, persistent source/activity updates in Ash, and split resource/worker tests into separate ≤5-file tasks as needed. Run focused acquisition/worker and upload regression suites.
- [ ] **H3:** only after H1/H2, expose protected HLS API/web approval and later installed-extension integration, with approved B8/B9 and real completed-recording/browser evidence. Write a fresh bounded task list against landed interfaces; no cookies/scraping, unrestricted fetching or origin/TLS weakening. Endpoint work is not part of M1 or assigned to the standalone producer.

### L1 — Remaining live-library integration, without redesign

**Dependencies:** Checkpoint E; C4/H3 for their respective UI features. **Scope:** small/medium per slice, index/component/backend bounded status read and adjacent tests (≤5 primary files each).

- [x] Add simple live Cinder page refresh and bounded execution labels across the current visible list, preserving newest-first pagination and URL input guards. Do not issue unbounded per-row job queries; add one bounded status read if needed, not a catalogue.
- [x] Extend existing upload/cover/status journeys and accessibility/browser evidence; do not rebuild completed read-only pages, search, filters or a recovery dashboard. Browser proof covers create/queued/reconnect; processing transitions are automated PhoenixTest evidence, not a claimed browser worker journey.
- [ ] Extend HLS-specific list/detail journeys after H3 provides that source. This remains gated and is not counted as completed by upload/cover work.
- [x] Run list/detail PhoenixTest, assets and isolated `mix ci`; verify live list updates/reconnect in a real browser. Only then assess remaining W1/W3/W4/W6 coverage.

**Verification for L1:** `MIX_TEST_PARTITION=_upload_cEWbsB mix test test/sound_shelf_web/live/audiobook_live`; `mix assets.build`; `MIX_TEST_PARTITION=_upload_cEWbsB mix ci`; real-browser list/reconnect check. H1–H3 require a fresh concrete breakdown after the producer interface lands, not speculative production modules now.

## Questions/assumptions to take to the supervisor, not an absent-operator inbox

- [ ] Confirm single queue-consuming node and hard-link-capable local disk; proposed 20-hour job/24-hour rescue budgets are not yet tested against representative long recordings.
- [ ] Confirm whether real old Audiobook rows exist before migration; no automatic ownership adoption/re-enqueue is planned.
- [x] Confirm optional tag mapping during P1 before worker cleanup/UI exposure and arrange an authorized representative local recording for U14 evidence. Supported-content fixture preservation is a prerequisite now, not a later follow-up; if a genuine new preservation policy is needed, report it before destructive cleanup. No private signed URLs/content or unapproved originals-retention mode are needed for this plan.
- [ ] Keep the HLS feasibility operator STOP gate and remote-cover design approval distinct. No custom fetcher/parser/Mint fallback or reusable HLS transport is assumed selected.
