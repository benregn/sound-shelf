# Plan: Staged upload to verified MP3 candidate

Status: T1–T4 technical implementation complete, tested, independently reviewed, committed and pushed in a four-branch PR stack. All accepted review findings are fixed and re-reviewed. Human acceptance remains pending at Checkpoint C; no merge or deployment. Defaults below were accepted unchanged; observed evidence and explicit playback gaps are recorded in `todo.md` and `backend/docs/local-media.md`.

## Goal

Turn an existing owned staged MP3 into a private, normalized, verified MP3 candidate. First close a few useful staging regression gaps. Stop before publication, jobs or UI.

This is personal hobby software. Prefer a straightforward function calling existing storage/probe/runner code over a framework, exhaustive fault matrix or new abstraction. Implement the common path and credible failures; do not attempt to defend against every theoretical OS/filesystem failure.

Requirements: [initiative](../SPEC.md), [backend](../SPEC-audiobook-backend.md), [system design](../docs/system-design.md). Tasks: [todo.md](todo.md).

## What already exists

At planning baseline `2397618`:

- `Storage.stage_upload/3`, `resolve_upload/2` and `discard_upload/2` provide durable private reservations, generated identities, relative references, collision suffixes and streamed byte limits.
- Storage tests already cover MP3/M4A, exact byte limits, caller exit, ordinary/concurrent collisions, read/write/initial-sync/close failures and multiple ownership/symlink/cleanup failures.
- `Media.Probe` validates supported containers/codecs with constrained demuxers; `Media.Runner` provides shell-free, bounded execution and managed direct-child termination.
- No master preparation/publication or runnable import job exists.

Do not rebuild this foundation. The former plan's exhaustive staging fault/race matrix is **not** a prerequisite for this smaller milestone. Retain its existing safety regressions and honestly document any untested limitations. Checks have not been rerun during planning.

## Scope

Included:

- A small staging follow-up: growing input still respects the byte cap, collision exhaustion preserves existing entries, and a late sync failure cannot return successful durable staging.
- One MP3 preparation function: resolve owned source → probe → measure loudness → encode once → verify → return candidate.
- Private destination-local candidate storage; approved title/author override source tags.
- Real-media verification of codec/container, plausible duration, complete decoding, title/author and measured normalization.
- Safe bounded failures, source retention and best-effort cleanup of this attempt's files.

Excluded:

- AAC preparation, comprehensive optional-tag/chapter/artwork preservation, remote covers and HLS.
- Final publication/naming, database lifecycle/acceptance changes, migrations, Oban, retry infrastructure, downloads and both clients.
- New dependencies, generic workflow/filesystem/command abstractions, persistent verification records, cleanup schedulers or process sandboxes.
- Exhaustive syscall failure permutations, hostile same-UID race containment, power-loss guarantees and every possible exotic/malformed media variant.

Existing AAC/M4A staging and probing must keep working. This MP3-only increment does not claim full B4/B5 preservation or any completed backend workflow.

## Simple implementation shape

- Extend `SoundShelf.Storage` only enough to create and discard an owned private candidate attempt under the current book reservation.
- Add `SoundShelf.Media.prepare_mp3(staged_reference, metadata, opts)` for technical preparation. Metadata for this increment is bounded nonblank title/author; do not silently accept optional metadata that is not implemented.
- Reuse `Probe`, `Runner` and the backend format allowlist. Keep verification helpers in `Media` initially; extract another module only if the resulting code actually needs it.
- Return `{:ok, candidate_result}` only after all verification passes, otherwise `{:error, safe_reason}`. A small result contains the owned relative candidate reference and observed media facts. It is neither a published master nor permission to mark an audiobook ready.
- Roots, executables, limits and test callbacks are trusted options, never HTTP input. No client-selected output paths, FFmpeg flags or verification proof.

Use an exclusively created private attempt directory with a generated name beneath the owned book directory. A fixed candidate basename inside it starts absent, so FFmpeg can use no-overwrite mode. Reuse existing ownership checks before access/cleanup; do not invent a second catalogue or ownership subsystem.

On ordinary failure, delete only this attempt's known candidate and empty directory where safe, preserve the staged source, and retain the primary error if cleanup fails. Log only generated identity/operation/safe reason. Unexpected files are left alone; no recursive book deletion. Caller death may leave a private candidate; acceptable leftovers need no sweeper.

## Proposed defaults

These are reviewable implementation defaults, not verified results:

- Target **−16 LUFS** as required by the spec; standard two-pass FFmpeg `loudnorm`, no lossy intermediate.
- MP3 output with `libmp3lame -q:a 2`; true-peak target **−2 dBTP** for encoding headroom. Preserve supported source sample rate and mono/stereo layout explicitly; no format/stereo/compression controls.
- Title maps to title; author maps to artist. Use straightforward source metadata copying where supported. Full optional metadata/chapter/artwork preservation is the following increment, not a requirement to solve here.
- On representative, sufficiently long fixtures: loudness within **±1 LU**, encoded true peak **≤ −1 dBTP**, duration difference **≤ max(0.25 seconds, 0.5% of source duration)**.
- Silent/unmeasurable audio returns a clear error rather than fabricated normalization success.
- Full media passes have a finite configurable **six-hour per-invocation timeout**; retain existing probe/output limits. Tests inject short deadlines. Document that multiple passes have cumulative budgets; this is not a six-hour total deadline.

Before coding, check installed FFmpeg help and official documentation for the exact normalization/encoder/input options. Validate the simple defaults with real fixtures; do not design an encoder policy framework. If they cannot meet the agreed target without a processing-policy change, stop and discuss rather than weakening assertions or adding options.

## Safety proportional to the task

Keep the safeguards already required by the spec:

- Shell-free argument arrays, null stdin, bounded output/time, safe errors and no network access.
- Apply approved-demuxer/protocol/local-reference restrictions to every measurement/encode/decode input, not just the initial probe. Add focused regression evidence for the new commands using existing hostile fixtures/sentinel patterns; no new attack-testing framework.
- Check owned storage, never overwrite existing files, retain sources, and never expose candidates as masters.
- Probe plus strict full decode plus source-relative duration comparison: a decodable truncated file is not automatically good enough. No claim of original-book completeness.

Retain documented boundaries: filesystem checks are not race-free syscalls against hostile same-UID processes/admins; the runner manages direct children, not a guaranteed process tree. Do not reopen OS containment work. Stop if an in-scope spec safeguard cannot be met simply; do not silently weaken it.

## Ordered work

1. **T1 — Finish practical staging regressions.** Three focused cases above, necessary small fixes only.
2. **T2 — Prepare a normalized owned MP3 candidate.** Real common path, with internal/unverified results until T3 supplies the final success gate.
3. **T3 — Return success only for a verified candidate.** Integrity, metadata, loudness and representative failure/isolation regressions.
4. **T4 — Demonstrate and document the technical slice.** Generated mono/stereo examples, optional authorized local recording, final checks and clear deferred work.

Checkpoint after T1: staging tests and backend gates pass; review before preparation.
Checkpoint after T3: real preparation/verification and failure tests pass; backend gates pass.
Final checkpoint after T4: human accepts evidence; stop before AAC, publication or jobs.

Tasks and detailed acceptance criteria live in `tasks/todo.md`. Work is sequential. The implementation request authorizes MiniMax implementers, Codex review, frequent commits/pushes, and one stacked branch per task. Merge and deployment remain unauthorized. Split any task that grows beyond roughly five primary files or one focused session.

## Verification rules

- Before implementation, inspect the worktree and establish the backend baseline: `mix compile --warnings-as-errors`, `mix assets.build`, `mix ci`; confirm Postgres and FFmpeg/FFprobe. Use only the configured test database/test-owned storage.
- For new behavior/bugs: failing test → smallest fix → focused tests → compile → inspect diff. For existing correct behavior, missing regression coverage need not require a production change; a targeted temporary guard mutation can confirm the test is meaningful.
- Keep tests async and filesystem work beneath ExUnit `:tmp_dir`. Inject only necessary per-call options; no global application-env/cwd changes or generic fault framework.
- Use real FFmpeg/FFprobe for successful preparation, loudness, corrupt/truncated controls and input isolation. Doubles are for narrow command/measurement faults, not evidence of successful media processing.
- Test a few credible failures: nonzero command exit/timeout, invalid measurement output, corrupt/truncated candidate and cleanup refusal/failure. Reuse existing runner tests rather than repeating every runner scenario at every layer.
- Run mixed storage/probe/preparation tests with two seeds at the final checkpoint. Preserve existing tests and all quality gates; no suppressions, skipped tests or weakened tolerances.
- Documentation goes in `backend/docs/local-media.md`; keep the backend README focused on setup/configuration.

## Completion and approval

Record observed versions/settings, source/candidate duration, loudness/peak, title/author, source retention and failure results without private media/paths. Play a candidate from an authorized local recording if available; otherwise report the real-recording/manual-playback gap. No browser/durable-execution/download claims.

This slice advances local staging/isolation and MP3 master preparation only. Next is AAC plus supported metadata/chapters/existing artwork, followed by durable acceptance/execution/publication. Existing premature source clearing in `mark_ready` is a later lifecycle task; this slice never calls it.

The implementation request approves this hobby-sized scope and the proposed defaults. At the planning baseline only these documents existed; implementation evidence is tracked in `todo.md` and the local-media documentation.
