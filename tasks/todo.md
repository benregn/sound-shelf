# Tasks: Staged upload to verified MP3 candidate

Status: T1 and Checkpoint A complete, including independent Codex review (no findings). T2 is implemented on `feat/mp3-t2-candidate`: the Storage candidate-attempt portion and the Media preparation portion are both committed with observed evidence. The independent T2 review returned one accepted P2 finding about metadata keys; fixed in `e63152b` and independently re-reviewed by Codex with verdict OK, no remaining findings. T2 is accepted (stacked draft PR #9). T3 is implemented on `feat/mp3-t3-verification` with observed evidence. The independent T3 review returned two accepted P1 findings about the test evidence (the candidate controls ran before the real encode, and the isolation evidence covered only the verification argument array); both are fixed in `b690ded` with new guard-mutation evidence, and independently re-reviewed at `735dd95` with verdict OK and no findings. T3 and Checkpoint B are accepted. T4 is implemented on `feat/mp3-t4-demo`: the demonstration and the documentation are committed with observed evidence. The independent T4 review returned two accepted P2 documentation findings (the example candidate path and the failure-reason list); both are fixed in `50c8c34` and independently re-reviewed with verdict OK, no findings. T1–T4 technical work is complete and pushed as four stacked draft PRs (#8, #9, #11, #12). Checkpoint C awaits human acceptance. Each task uses a stacked branch, MiniMax implementation, and Codex review before advancing.

See [plan.md](plan.md) for scope, proposed defaults, boundaries and verification rules. Keep this personal-project increment simple: no exhaustive fault matrix, generic infrastructure or speculative modules.

All commands below run from `backend/`. Proposed test paths become runnable when created. All tasks require relevant docs to describe observed behavior, not promised behavior.

## Before implementation

- [x] User approves scope and proposed media defaults in `plan.md` (implementation request; no defaults changed).
- [x] Inspect worktree and applicable backend instructions; preserve unrelated work. Starting branch: `main` at `2397618`; only supplied `tasks/plan.md` and `tasks/todo.md` were untracked.
- [x] Confirm Postgres, `ffmpeg -version` and `ffprobe -version`. Observed on `feat/mp3-t1-staging` at `7557e13`: Postgres accepting connections on `/tmp:5432`, FFmpeg/FFprobe `8.1.1` (Homebrew build with `libmp3lame`), Erlang/OTP 29 (`erts-17.0.6`), Elixir `1.20.4`.
- [x] Establish baseline: `mix compile --warnings-as-errors`, `mix assets.build`, `mix ci`. Observed before any edit: compile clean, assets built, `mix ci` passed with `102` tests.
- [x] Record environmental blockers separately; do not change checks/dependencies to get green. No environmental blocker observed; no check, dependency or gate was changed.
- [x] T2 storage baseline on `feat/mp3-t2-candidate` at `8d27e92`: `mix compile --warnings-as-errors` clean, focused storage/probe suite green (50 tests), FFmpeg/FFprobe `8.1.1` with `libmp3lame` and Postgres available as recorded above.

## T1 — Finish practical staging regressions

**Description:** Add three missing, useful regressions to the existing staging implementation. Fix only failures they actually expose; do not recreate the former exhaustive staging matrix.

**Acceptance criteria:**

- [x] A source that grows during copying is still stopped by the streamed byte limit, returns `:upload_too_large`, and does not damage an existing reservation. Use an existing read callback/test-owned source rather than timing-dependent writes. Observed: the injected `copy_read_fun` appends to the test-owned source during the copy; staging returns `{:error, :upload_too_large}`, the pre-existing reservation keeps its bytes and stays resolvable, and the failed attempt leaves no `.upload.mp3`. Existing behavior was already correct; only a regression was added (guard mutation proof below).
- [x] When all 100 supported reservation names are occupied, staging returns `:reservation_exhausted` and preserves those entries. No extra recovery/name-allocation infrastructure. Observed: `{:error, :reservation_exhausted}`, all 100 occupied names and their contents preserved, no `Book (100)` directory created. Existing behavior was already correct; only a regression was added.
- [x] A representative late durability-sync failure cannot return successful staging; safe best-effort cleanup preserves the primary error and unrelated files. Add a minimal per-call sync seam only where required, not an injectable filesystem abstraction. Observed: a per-call `sync_directory_fun:` seam was added to `Storage`; a failing book-directory sync returns `{:error, :sync_failed}`, never a reference; with cleanup refused by an unexpected file the primary error stays `:sync_failed`, the log keeps `reason=sync_failed`, and the unexpected file, owner marker, sibling reservation and outside sentinel survive.

**Verification:**

- [x] `mix test test/sound_shelf/storage_test.exs test/sound_shelf/media/probe_test.exs` — observed `50` tests passed (25 storage, 25 probe).
- [x] `mix compile --warnings-as-errors` — observed clean compile, no warnings.
- [x] Review assertions for unchanged existing entries/source, exact errors and absence of false success. Existing correct guards may need only tests; demonstrate the relevant test fails without its guard where useful. Observed guard mutations: removing the streamed byte cap made the growth regression fail with a false success (`{:ok, "Author/Book (1)"}`); raising the reservation attempt limit to 101 made the exhaustion regression fail with a false success (`{:ok, "Author/Book (100)"}`). Both mutations were reverted. The two late-sync regressions failed before the seam existed and pass after it.

**Dependencies:** Baseline and approval.

**Likely files:**

- `backend/lib/sound_shelf/storage.ex`
- `backend/test/sound_shelf/storage_test.exs`
- `backend/docs/local-media.md` if documented behavior changes

**Scope:** Small/medium; at most three primary files. Stop after the three cases, not every possible open/sync/race permutation.

## Checkpoint A — Staging is sufficient for this milestone

- [x] T1 and unchanged storage/probe regressions pass. Observed: focused suite `50` passed; full `mix ci` `106` passed (baseline was `102`).
- [x] `mix compile --warnings-as-errors`, `mix assets.build`, `mix ci` pass. Observed after T1: compile clean, assets built, `mix ci` passed.
- [x] Review confirms remaining theoretical fault/race gaps are not being represented as solved or used to justify extra infrastructure. Independent `openai-codex/gpt-6.1-sol:medium` review of T1 through `56681b8`: no findings, verdict OK. Reviewer inspected committed diff and source; parent independently reran focused tests (50 passed, seed 49470) and warnings-as-errors compilation. Full CI/assets/mutation evidence remains worker-reported. Earlier `codex/` launch failed before execution; user supplied the corrected `openai-codex/` provider. T1 draft PR: https://github.com/benregn/sound-shelf/pull/8.

## T2 — Prepare a normalized owned MP3 candidate

**Description:** Implement the shortest real source-to-candidate path using existing storage/probe/runner code. Candidate production remains explicitly internal/unverified until T3; no public preparation success or ready transition yet.

**Storage portion (committed):** the owned candidate-attempt allocation/cleanup interface is implemented and committed.

- Observed: `Storage.allocate_candidate_attempt/2` reuses the canonical owner-marker check, creates an exclusively created `0700` attempt directory named `.attempt-<uuid v7>` beneath the owned book directory, and returns the fixed absent candidate path `candidate.mp3` inside it with the relative attempt/candidate references. No caller-supplied output path or flag is accepted.
- Observed: `Storage.discard_candidate_attempt/2` rechecks ownership, removes only that attempt's known candidate and its empty attempt directory, retains the staged source and sibling books, leaves unexpected files and nested directories alone (returning `{:error, :unexpected_files}` and keeping the attempt directory), and refuses a candidate that is not an owned regular file (`{:error, :cleanup_failed}`). Results are safe reasons, so a caller can keep its primary error.
- Verification: `mix test test/sound_shelf/storage_test.exs test/sound_shelf/media/probe_test.exs` — observed `58` tests passed (33 storage, 25 probe). `mix compile --warnings-as-errors` — observed clean compile. `mix format --check-formatted`, `mix credo --strict` and `mix ex_dna --max-clones 0` — observed no findings.
- Guard mutation evidence: removing the regular-file refusal in candidate cleanup made the symlink regression fail; replacing the empty-directory removal with a recursive removal failed three cleanup regressions; dropping the ownership recheck in cleanup made the forged-attempt regression fail. All mutations were reverted.

**Media portion (committed):** `SoundShelf.Media` prepares an owned candidate with real FFmpeg; the result stays explicitly unverified.

- Interface: `SoundShelf.Media.prepare_candidate/3` is `@doc false` and returns `{:ok, %SoundShelf.Media.Candidate{}}` with `status: :unverified`, the owned relative `candidate_reference`, the preserved `sample_rate`/`channels`, the `source_duration` and the measured values. It is not a public preparation success and not a published master. `metadata` is `%{title: title, author: author}` and both must be nonblank and at most 512 characters; they become the candidate's `title` and `artist` tags.
- Observed path: resolve the owned staged source through `Storage.resolve_upload/2`, probe it with `Media.Probe`, measure with one FFmpeg `loudnorm` pass that writes to the `null` muxer, then encode once with `libmp3lame -q:a 2` into the generated attempt directory with `-n` (no overwrite), an explicit `-ar` source rate and `-ac` source layout. There is no lossy intermediate and no second encode.
- Observed settings: `loudnorm=I=-16.0:TP=-2.0` with `measured_I`, `measured_TP`, `measured_LRA`, `measured_thresh` and `offset` from the measurement pass, `linear=true`, `print_format=json`, `stats_file=-`. Both invocations use `-protocol_whitelist file`, the forced `mp3` demuxer, `-nostdin` and a six-hour per-invocation deadline (21,600,000 ms) with a 262,144-byte stdout and stderr limit. FFmpeg/FFprobe `8.1.1` (Homebrew full build, `libmp3lame` enabled).
- Observed real output on generated 12-second fixtures: mono source at -24.44 LUFS produced a 44,100 Hz mono MP3 measuring -15.6 LUFS and -8.4 dBFS true peak; stereo source at -22.04 LUFS produced a 44,100 Hz stereo MP3 at -15.9 LUFS and -10.3 dBFS; both kept the entered title and artist and the 12.000-second source duration. A source with a 20 LU loudness range fell back to FFmpeg's dynamic mode and still measured -15.7 LUFS at 44,100 Hz mono.
- Observed failures: an AAC source returns `{:error, :unsupported_format}` while AAC staging and probing keep working; silent audio returns `{:error, :unmeasurable_audio}`; an unreadable measurement report returns `{:error, :invalid_measurement}`; a failed encode returns `{:error, :command_failed}`, keeps the staged source and removes only this attempt's files. A cleanup refused by an unexpected file keeps the primary error and logs `candidate_cleanup_failed` with the generated identity and the safe reason.
- Verification: `mix test test/sound_shelf/media/master_test.exs test/sound_shelf/storage_test.exs test/sound_shelf/media/probe_test.exs` — observed `70` tests passed with seed `812347` and `70` with seed `764542`. `mix compile --warnings-as-errors`, `mix format --check-formatted`, `mix credo --strict`, `mix ex_dna --max-clones 0` and `mix reach.check --arch --smells` — observed clean. `mix assets.build` — observed built. Full `mix ci` — observed `126` tests passed.
- Guard mutation evidence: removing the explicit `-ar` failed the invocation capture test; changing the target to -20 LUFS failed three loudness assertions; removing the failure cleanup left the attempt directory behind and silenced the cleanup warning; removing the measured values dropped the mono fixture from linear to dynamic mode. All mutations were reverted.
- Still open for T3: candidate verification (codec, duration, full decode, title/author, measured loudness and encoded true peak), the public preparation success and the isolation regressions.

**Review finding (fixed and re-reviewed):** the independent Codex T2 review raised one accepted P2 finding at `backend/lib/sound_shelf/media.ex` (`labels/1`): the `%{title: title, author: author}` pattern matched maps with extra keys, so unsupported optional metadata such as `chapters` or `artwork` was silently ignored, against the plan rule "do not silently accept optional metadata that is not implemented".

- Fix: `labels/1` now matches only a map with exactly the implemented `title` and `author` keys (`when map_size(metadata) == 2`); any other metadata shape still returns the safe `{:error, :invalid_metadata}`.
- Red first: the new regression `rejects metadata that carries optional keys this increment does not implement` failed before the fix with a false success (`{:ok, %SoundShelf.Media.Candidate{}}` for a metadata map carrying `chapters`), and passed after it. Removing the `map_size` guard is the equivalent guard mutation.
- Regression: `backend/test/sound_shelf/media/master_test.exs` rejects a `chapters` key and an `artwork` key with `:invalid_metadata` and asserts that no attempt directory is left behind.
- Scope: no other behavior changed; T3 work was not started. Codex (`openai-codex/gpt-6.1-sol:medium`) independently re-reviewed `e63152b`: exact-key validation and regression confirmed, no new defects, verdict OK. Reviewer inspected source/diff; test runs remain worker-reported for this fix. Parent independently ran the preceding T2 suite (69 passed, seed 792438) and compile. PR: https://github.com/benregn/sound-shelf/pull/9.

**Acceptance criteria:**

- [x] Allocate a private generated attempt beneath the owned reservation and encode without overwriting any existing file. Reuse existing ownership checks; ordinary failure removes only this attempt's known files where safe and retains the source. Supplied output paths and arbitrary media flags are not inputs. Observed: the attempt directory comes from `Storage.allocate_candidate_attempt/2`, the encode uses `-n` and the generated candidate path only, a failed encode removes the attempt's candidate and empty directory, keeps the staged source and logs the cleanup failure with the primary error intact.
- [x] Real mono/stereo MP3 fixtures go through measurement and one `libmp3lame` output encode using the reviewed defaults. Preserve supported source rate/layout and apply entered title/author. AAC preparation is clearly unsupported, while existing AAC staging/probing stays intact. Observed: mono and stereo fixtures measured and encoded once each, kept 44,100 Hz and their channel layout, and carry the entered title and artist; the AAC source is rejected with `:unsupported_format` and still stages and probes.
- [x] Every FFmpeg input uses shell-free arguments and the required local-input restrictions and finite limits. Confirm actual installed FFmpeg/options and record command behavior; introduce no separate verification module or generic command pipeline unless concrete code complexity warrants it. Observed: both invocations are argument arrays with `-protocol_whitelist file`, the forced `mp3` demuxer and `-nostdin`, and the captured invocation log shows exactly one encoder invocation; the installed FFmpeg 8.1.1 `loudnorm` behaviour was read from the filter help and the upstream source.

**Verification:**

- [x] `mix test test/sound_shelf/media/master_test.exs test/sound_shelf/storage_test.exs test/sound_shelf/media/probe_test.exs` — observed `70` tests passed with seed `812347` and `70` with seed `764542`.
- [x] `mix compile --warnings-as-errors` — observed clean compile, no warnings.
- [x] Independently inspect real candidate codec, sample rate/channels and title/artist tags. Inspect captured invocation arguments to establish no lossy measurement/intermediate encode and no unintended resampling. Observed: `ffprobe` on the real candidates reports `mp3`, 44,100 Hz, 1 or 2 channels and the entered title/artist; the captured invocations show a `null` measurement output, one `libmp3lame -q:a 2` encode, an explicit `-ar`/`-ac` and no intermediate file.

**Dependencies:** T1 and checkpoint A.

**Likely files:**

- `backend/lib/sound_shelf/storage.ex`
- `backend/lib/sound_shelf/media.ex` (new)
- `backend/test/sound_shelf/storage_test.exs`
- `backend/test/sound_shelf/media/master_test.exs` (new)
- `backend/test/support/media_fixtures.ex`

**Scope:** Medium; five primary files. Keep source-to-candidate behavior together; split before coding if it exceeds a focused session. Do not expose an unverified result as verified merely to finish T2.

## T3 — Return success only for a verified candidate

**Description:** Complete `Media.prepare_mp3/3` by requiring real candidate verification. Keep helpers in the same ordinary media module initially.

**Implementation (committed on `feat/mp3-t3-verification`):**

- Interface: `SoundShelf.Media.prepare_mp3/3` is public and returns `{:ok, %SoundShelf.Media.Prepared{}}` with the owned relative `candidate_reference`, the preserved `sample_rate`/`channels`, the decoded `source_duration` and candidate `duration`, the measured `loudness` (integrated LUFS) and `true_peak` (dBTP) of the encoded candidate, the measured `source_loudness` and the `normalization_type` of the encode. The result carries no absolute attempt path, no raw diagnostics and no attempt detail. It is a private candidate, not a published master and not a ready transition.
- The internal `Media.prepare_candidate/3` and its explicitly unverified `Candidate` struct are removed. There is one orchestration and one public success path, so there is no internal skip-validation entry point and no duplicated candidate/public path. The attempt context (`SoundShelf.Media.Attempt`, `@moduledoc false`) stays private inside the module and never leaves it.
- Verification order (first failure wins): strict full decode with the encoded loudness and true peak measured in the same pass, probed codec/container, decoded duration against the decoded source duration, entered title and author, integrated loudness tolerance, encoded true peak.
- One real pass verifies the candidate: `ffmpeg -v error -xerror -stats_period 3600 -progress pipe:2 -protocol_whitelist file -f mp3 -i <candidate> -af loudnorm=I=-16.0:TP=-2.0:print_format=json:stats_file=- -f null -`. The strict decode has to complete (a nonzero exit or any diagnostic line that is not a progress block is a decode failure), and the same pass reports the encoded loudness and true peak and the decoded duration. The measurement pass reports the decoded source duration the same way, so both durations are compared as decoded audio. `-stats_period 3600` bounds the progress output of a long recording.
- Durations are compared as decoded audio, not as container durations: an MP3 container can report the duration its encoder recorded, so a truncated file can claim the length of the recording it came from. Observed: truncating a complete candidate to half its bytes still reports 12.000 s through `ffprobe`, while its decoded duration is 5.800 s.
- Approved thresholds: integrated loudness within one LU of -16 LUFS, encoded true peak at or below -1 dBTP, duration difference at most `max(0.25 s, 0.5 % of the decoded source duration)`, MP3 codec and container, exact entered title and artist.
- Encoding is unchanged: one `libmp3lame -q:a 2` encode at the source rate and layout, `-2 dBTP` loudnorm target, the standard two-pass measurement, `-n` no-overwrite, and the source is always retained. The measurement, encode and verification passes each get their own six-hour deadline, so the budget is the sum of three, not a six-hour total. No database, publication or lifecycle behaviour changed, and no dependency, module or generic command pipeline was added.

**Observed real results (FFmpeg/FFprobe 8.1.1, generated 12-second fixtures):**

- Mono: 44,100 Hz, 1 channel, decoded source duration 12.0 s, decoded candidate duration 12.0 s, source loudness -24.01 LUFS, encoded loudness -16.0 LUFS, encoded true peak -8.38 dBTP, linear normalization.
- Stereo: 44,100 Hz, 2 channels, decoded source duration 12.0 s, decoded candidate duration 12.0 s, source loudness -22.04 LUFS, encoded loudness -16.0 LUFS, encoded true peak -10.33 dBTP, linear normalization.
- The independent `ffprobe` of the candidate reports `mp3`, the source rate and channel count, and the entered title and artist.

**Observed failures and isolation:**

- A corrupt candidate (the tail of the encoded file overwritten with zeros) fails the strict decode with `:decode_failed`; the source survives and the attempt is removed. The candidate controls act at the verification stage, after the real encode produced the candidate, so the decode gate is what rejects them.
- A shortened but decodable candidate (a real 7-second recording with the same tags and the same normalized loudness) fails with `:duration_mismatch`. The strict decode alone accepts it, so the duration check is what rejects it.
- A silent candidate returns `:unmeasurable_audio`, a malformed verification report returns `:invalid_measurement`, and a non-finite observation (`"-inf"`) returns `:unmeasurable_audio`; none of them report a verified result.
- A candidate with other tags returns `:metadata_mismatch`, a candidate at the source level returns `:loudness_out_of_range`, and a candidate whose true peak reaches +2.28 dBTP returns `:true_peak_too_high`.
- A nonzero encode exit returns `:command_failed`, a hanging verification pass returns `:timeout`, an unreadable measurement report returns `:invalid_measurement`, and an AAC source returns `:unsupported_format`.
- A failed verification keeps the staged source, removes this attempt, leaves another book in the same storage root untouched and never encodes a second time (the captured invocation log shows exactly one `libmp3lame` invocation).
- A refused cleanup keeps the primary error and logs `candidate_cleanup_failed` with the generated identity and the safe reason `unexpected_files`.
- Isolation is behavioral, not only an argument-array assertion. A disguised playlist candidate cannot read a sibling FIFO sentinel: the forced `mp3` demuxer rejects it and the run fails fast with `:decode_failed` instead of blocking. The same holds for a hostile source substituted into the real measurement pass and into the real encode pass through the trusted executable seam, after the initial successful probe; both reject it with `:command_failed`. The positive control, the same playlist without the demuxer and protocol restrictions, reaches the sentinel and blocks until the deadline (`:timeout`). Removing the forced `-f mp3` demuxer from the measurement pass, from the encode pass or from the verification pass was caught by these controls: the run then reached the sentinel and returned `:timeout` instead of the expected safe error.

**Review findings (fixed and re-reviewed):** the independent Codex T3 review raised two accepted P1 findings about the test evidence.

- Finding 1: the candidate controls ran their snippet before FFmpeg, so they created the candidate path while the encode was still starting. The review predicted that the encode would then refuse the existing output and fail before the verification. Observed on the installed FFmpeg 8.1.1: the `-n` refusal prints `File '...' already exists. Exiting.` and `Error opening output file ...` on stderr but **exits with status 0**, so the runner saw a normal exit and the pipeline continued. The suite was green and the invocation log showed three invocations, but the second one was a no-op encode: the candidate the verification read was the file the control had written, never an encoded candidate. The evidence was false, and the reviewer's predicted failure mode was wrong for this build.
- Fix: the candidate controls now act at the verification stage, after the real encode produced the candidate. Each control copies the encoded candidate aside before it changes it, and the regression asserts that this copy is a real 12-second MP3 with the entered title and artist, that the invocation log shows the measurement, the encode and the verification in that order, and that the failure is the expected one. The fake-report and hang hooks stay before the verification, as they were.
- Finding 2: the isolation evidence covered only the verification invocation; the measurement and the encode were only checked as argument arrays. Fix: two focused regressions substitute a hostile playlist for the real source in the real measurement invocation and in the real encode invocation through the trusted executable seam, assert the invocation really ran with the substituted input, assert the safe rejection instead of a block, and keep the unrestricted positive control that reaches the sentinel. The FIFO and its symlink are cleaned up through `on_exit` registered before any child process starts. The staged source and the stored ownership guarantees are untouched; only the trusted input array is substituted.

**Guard mutation evidence (all reverted):** disabling the duration check made the shortened control succeed; disabling the loudness check made the unnormalized control succeed; disabling the true peak check made the peaky control succeed; disabling the tag check made the wrong-tag control succeed; making the decode gate accept the runner failure made the corrupt control succeed. Each mutation produced a false `{:ok, ...}` result rather than an earlier encode failure, so every control fails at its intended gate. Removing the forced `-f mp3` demuxer from the measurement pass, the encode pass or the verification pass made the matching isolation control reach the sentinel and return `:timeout`. Removing the encode title metadata made the recorded candidate check fail, so that assertion is not vacuous.

**Verification:**

- [x] `mix test test/sound_shelf/media/master_test.exs test/sound_shelf/media/probe_test.exs test/sound_shelf/storage_test.exs` — observed `84` tests passed (26 master, 25 probe, 33 storage), with seeds `812347` and `764542`. The focused master file alone was observed at `26` passed with seed `0`.
- [x] `mix compile --warnings-as-errors` — observed clean compile, no warnings. `mix format --check-formatted`, `mix credo --strict` and `mix ex_dna --max-clones 0` — observed no findings.
- [x] `mix assets.build` — observed built. Full `mix ci` — observed `140` tests passed.
- [x] Independently measure/decode the output. The real candidates were probed with `ffprobe` and measured with `loudnorm`; the duration check was confirmed to use the decoded duration by truncating a complete candidate (container duration 12.000 s, decoded duration 5.800 s) and by the shortened control, which decodes cleanly and is still rejected.
- [x] Inspect the error and log output for raw diagnostics and private paths — the errors are safe atoms and the only log line carries the generated identity and the safe reason. The captured invocation log shows the three argument arrays; no absolute path or diagnostic text is returned.

**Known limitation found while fixing the review findings (no production change made):** the installed FFmpeg 8.1.1 exits with status `0` when the `-n` no-overwrite check refuses to open the output. It prints `File '...' already exists. Exiting.` and `Error opening output file ...` on stderr and still returns success. `SoundShelf.Media` therefore relies on `-n` plus `candidate_written?/1`, which only checks that a regular file exists at the generated candidate path. The candidate path starts absent inside an exclusively created attempt directory, so no public path reaches this today, but a stale file at that path would be accepted as the encoded candidate. Codex re-review confirmed no in-scope reachable defect because allocation exclusively creates the directory and checks absence; hostile same-UID races remain explicitly excluded. No extra production hardening is needed for this milestone.

**Review accepted:** independent `openai-codex/gpt-6.1-sol:medium` re-review at `735dd95` confirmed both P1 findings resolved and no new defects. Parent independently reran 84 focused tests (seed 567311) and warnings-as-errors compilation; full CI/assets and mutation evidence remains worker-reported. T3 draft PR: https://github.com/benregn/sound-shelf/pull/11. The preparation path is now documented in `backend/docs/local-media.md` by T4. The verification describes the supplied recording only and is no claim that a source contains an entire book. The verification reports the codec and container that `SoundShelf.Media.Probe` enforces, so that check cannot fail on its own.

**Acceptance criteria:**

- [x] Success requires expected codec/container, nonzero source-relative duration, strict full decoding, requested title/author, integrated loudness within the approved tolerance and acceptable encoded true peak. Generated mono/stereo fixtures pass; known-corrupt and deliberately shortened-but-decodable fixtures fail the appropriate checks. Verification describes the supplied recording, not book completeness. Observed: see the real results above; the corrupt candidate fails the decode, the shortened one fails the duration, the silent, malformed, non-finite, wrong-tag, too-loud and too-peaky controls each fail their own check.
- [x] Nonzero exit, timeout, malformed/non-finite measurement and silent/unmeasurable audio return bounded safe errors, never success/raw diagnostics. Failure retains the source; refused/failed candidate cleanup cannot replace the primary error, affect another book or launch another encode. A small representative test set is enough; reuse runner regressions instead of duplicating all of them. Observed: the safe atoms above, the retained source, the untouched sibling book, the single `libmp3lame` invocation and the primary error surviving a refused cleanup.
- [x] The new processing commands demonstrably respect local-input restrictions using existing hostile-fixture/sentinel patterns, including a disguised playlist/concat control. Trusted test invocations may exercise controls directly; no public arbitrary-path or skip-validation option is added. Return only the owned relative candidate reference and bounded observations; no database state or published path changes. Observed: the disguised playlist cannot read the sentinel, the positive control without restrictions reaches it, the controls use the trusted executable seam only, and the result carries no absolute path. The measurement and the encode invocations are covered behaviorally as well: a hostile source substituted into them is rejected with `:command_failed` instead of reaching the sentinel.

**Dependencies:** T2.

**Likely files:**

- `backend/lib/sound_shelf/media.ex`
- `backend/test/sound_shelf/media/master_test.exs`
- `backend/test/support/media_fixtures.ex`
- `backend/lib/sound_shelf/storage.ex` only for a demonstrated candidate-cleanup issue

**Scope:** Medium; up to four primary files. Split integrity and normalization/failure verification into separate reviewable increments if needed; do not invent a verification framework.

## Checkpoint B — Verified MP3 preparation

- [x] T2/T3 pass with real FFmpeg/FFprobe; candidate success is not mocked. Observed: the candidate is produced and verified by real FFmpeg 8.1.1 runs on generated mono and stereo fixtures; only narrow measurement faults use a test-owned executable.
- [x] Real corruption/truncation and focused isolation/failure regressions pass. Observed: the corrupt candidate, the decodable shortened candidate, the silent, malformed, non-finite, wrong-tag, too-loud and too-peaky controls and the disguised playlist sentinel control all fail as intended, with the source retained.
- [x] `mix compile --warnings-as-errors`, `mix assets.build`, `mix ci` pass. Observed after T3: compile clean, assets built, `mix ci` passed with `140` tests.
- [x] No source deletion, publication, ready transition, remote fetching, extra dependency or generic infrastructure has appeared. Observed: the diff touches `backend/lib/sound_shelf/media.ex`, `backend/test/sound_shelf/media/master_test.exs`, `backend/test/support/media_fixtures.ex` and `tasks/todo.md`; `Storage` was not changed, no dependency was added and no lifecycle or database behaviour changed. The review fixes touch only `backend/test/sound_shelf/media/master_test.exs` and this file.
- [x] Independent T3 re-review returned no findings (verdict OK at `735dd95`); Checkpoint B accepted.

## T4 — Demonstrate and document the technical slice

**Description:** Exercise staging through verified preparation and record a short, reproducible handoff. This is a technical demo, not an import UI or durable-job milestone.

**Implementation (committed on `feat/mp3-t4-demo`):**

- No production code changed in this task. `SoundShelf.Media` and `SoundShelf.Storage` are untouched; the deliverable is the demonstration and its documentation.
- Documentation: `backend/docs/local-media.md` gained a `Verified MP3 preparation` section with the internal usage example, the settings and the verification thresholds, the result and the safe failure reasons, the observed results, and the budgets and boundaries. The staging section no longer claims that staging performs no normalization at all; it now points at the separate preparation step. `backend/README.md` points at the preparation API as well. No new configuration key was added: the preparation deadline is a trusted per-call option with a six-hour default, so there is nothing to configure in the runtime configuration.
- Demonstration: an ignored scratch script (`scratch/t4-demo/demo.exs`, not committed) generated real 20-second mono and stereo MP3s with FFmpeg, staged both through `Storage.stage_upload/3`, prepared both through `Media.prepare_mp3/3`, and then inspected each candidate with independent tools: `ffprobe` for the container, codec, rate, layout and tags, a full `ffmpeg -xerror` decode to the `null` muxer, and independent `loudnorm` and `ebur128` measurements.
- Observed environment: FFmpeg/FFprobe 8.1.1 (Homebrew full build with `--enable-libmp3lame`), Elixir 1.20.4, Erlang/OTP 29 (erts-17.0.6), Postgres accepting connections on `/tmp:5432`.

**Observed demo results:**

- Mono source (44,100 Hz, 1 channel): decoded source duration 20.0 s, candidate duration 20.0 s, source loudness -24.36 LUFS, candidate loudness -15.99 LUFS, candidate true peak -8.52 dBTP, linear normalization.
- Stereo source (44,100 Hz, 2 channels): decoded source duration 20.0 s, candidate duration 20.0 s, source loudness -22.33 LUFS, candidate loudness -16.00 LUFS, candidate true peak -10.05 dBTP, linear normalization.
- Independent `ffprobe` of each candidate reported the `mp3` container, the `mp3` codec, 44,100 Hz, the source channel layout and the entered title and artist. An independent full decode exited successfully with no diagnostics. An independent `ebur128` measurement reported -15.7 LUFS and -15.8 LUFS with -8.5 dBFS and -10.1 dBFS true peaks.
- Each preparation ran exactly three FFmpeg invocations in order: one measurement, one `libmp3lame` encode and one verification pass. Exactly one invocation encoded, the encode used `-n`, and the measurement wrote no file.
- The staged sources were still present and byte-identical after preparation.
- The generated sources carried their own title and artist tags; the candidates carried the entered title and author, so the entered values win.
- Observed failures in the same run: an AAC source returned `:unsupported_format`, a silent source returned `:unmeasurable_audio`, a blank title returned `:invalid_metadata`, and a one-millisecond deadline returned `:timeout`. The backend suite covers the remaining gates with real FFmpeg runs (`:decode_failed`, `:duration_mismatch`, `:metadata_mismatch`, `:loudness_out_of_range`, `:true_peak_too_high`).

**Boundaries recorded, not widened:**

- The installed FFmpeg 8.1.1 prints its `-n` refusal and still exits with status `0`, leaving the existing file untouched. The attempt directory is exclusively created and the candidate path starts absent, so no stale file can reach that path in scope, and no hardening was added for it. The same-UID ownership limits and the direct-child-only runner boundary are unchanged and still documented.
- No authorized representative local MP3 was supplied for this milestone. No personal media was searched for. The demonstration used generated signals only, no candidate was played by hand, and there is therefore no manual playback evidence. This gap is recorded in `backend/docs/local-media.md`.
- The verification describes the supplied recording only. It is no claim that a source contains an entire book, and nothing in this slice marks an audiobook ready, publishes a master or adds a job, download, HLS or browser path.

**Review findings (fixed and independently re-reviewed):** the initial independent Codex T4 review returned two accepted P2 findings, both about the documentation in `backend/docs/local-media.md`.

- Finding 1: the usage example showed the candidate reference as `A. Writer/The Long Book/.attempt-<uuid v7>/candidate.mp3`, but the staged reference above was reserved with the title `Book`, so its storage directory is `A. Writer/Book`. The entered title of `prepare_mp3/3` only becomes the candidate's tags; it never moves the candidate out of the reserved directory. Fix: the example now shows `A. Writer/Book/.attempt-<uuid v7>/candidate.mp3`, with one sentence stating that the candidate stays inside the staged reservation's directory and the entered title only sets the tags.
- Finding 2: the failure paragraph read like an exhaustive catalogue while it omitted `:executable_not_found`, `:candidate_allocation_failed` and the runner, probe and storage reasons that also propagate. Fix: the paragraph now reads "Safe reasons include ..." and adds that the list is not exhaustive, with examples such as `:executable_not_found`, `:candidate_allocation_failed`, `:output_limit`, `:runner_failed` and `:invalid_media`.

Scope: documentation prose only. No production code, test, dependency, configuration or behavior changed, and the automated results are unchanged (focused mixed suite `84` passed on seeds `812347` and `764542`; full `mix ci` `140` passed) because the change touches no executable code.

**Acceptance criteria:**

- [x] Generated mono/stereo MP3s run through staging → preparation → verified result with sources still present and private candidates independently probeable/decodable. Add a single integration regression only if the preceding tests do not already cover this complete path; avoid duplicate suites. Observed: both generated sources went through staging and preparation in the demo, and the candidates were probed, fully decoded and measured independently. No new test was added, because `backend/test/sound_shelf/media/master_test.exs` already covers the complete path: it stages a real MP3, prepares it, asserts the verified result, probes the candidate with `ffprobe`, measures it and asserts the staged source is still present.
- [x] Record versions, settings, source/output durations, measured loudness/peak, title/author precedence, relevant failures and the internal usage example. If an authorized representative local MP3 is available, inspect/play its candidate; otherwise explicitly report the real-recording/playback gap without blocking automated generated-media evidence or claiming it happened. Observed: see the demo results above and the `Verified MP3 preparation` section of `backend/docs/local-media.md`, which carries the usage example, the settings, the durations, the loudness and peak values, the title/author precedence, the safe failure reasons, the cumulative six-hour-per-invocation budgets and the explicit real-recording and manual-playback gap.
- [x] Final self-review confirms simple code, unchanged safeguards/gates, no secrets and honest scope. AAC/preservation, publication/jobs/downloads/HLS/browser checks remain deferred; this slice is not marked as completing whole backend acceptance cases. Observed: this task changed only documentation, the diff adds no code, no dependency, no configuration and no test; the storage, probe and preparation safeguards, the gates and the test tolerances are untouched; the committed text contains no media, no absolute private path, no diagnostic text and no secret. AAC/M4A preparation, metadata/chapter/artwork preservation, publication, jobs, downloads, HLS and browser checks stay deferred.

**Verification:**

- [x] `mix test test/sound_shelf/storage_test.exs test/sound_shelf/media/probe_test.exs test/sound_shelf/media/master_test.exs --seed 812347` — observed `84` tests passed.
- [x] Repeat the same mixed suite with `--seed 764542` to check async isolation. Observed `84` tests passed.
- [x] `mix compile --warnings-as-errors && mix assets.build && mix ci` — observed a clean compile with no warnings, built assets, and `mix ci` passing with `140` tests.
- [x] Inspect the demo output directly. Record only secret-free summaries, not media, absolute private paths or authenticated data. Observed: the demo output was inspected invocation by invocation; the committed documentation carries only durations, measured loudness and peak values, channel counts, versions and safe error atoms.

**Dependencies:** T3 and checkpoint B.

**Likely files:**

- `backend/docs/local-media.md`
- `backend/test/sound_shelf/media/master_test.exs` only for a missing integration regression
- `backend/README.md` only for a necessary configuration key/default
- `backend/config/runtime.exs` only for minimal timeout configuration if not already wired during preparation

**Scope:** Small/medium; up to four primary files. No architecture document or new evidence subsystem is needed for ordinary media defaults.

## Checkpoint C — Human acceptance and stop

- [x] Relevant automated checks pass with observed evidence and explicit manual gaps. Observed for T4: the mixed storage/probe/preparation suite passed with `84` tests on seeds `812347` and `764542`; `mix compile --warnings-as-errors`, `mix assets.build` and `mix ci` passed with `140` tests. The explicit manual gap is recorded in `backend/docs/local-media.md`: no authorized representative local recording was supplied, nothing was played by hand, and there is no manual playback evidence.
- [x] Final independent parent verification on the unchanged executable code at `50c8c34`: exact mixed suite passed 84 tests for seed 812347 and 84 for seed 764542; `mix compile --warnings-as-errors`, `mix assets.build` and full `mix ci` passed (140 tests, seed 368431; Credo/duplication/architecture gates clean). Expected safe cleanup warnings came from failure regressions, not compile warnings.
- [ ] Human reviews this technical milestone.
- [x] Stop here. Technical implementation stopped after T4; human acceptance remains pending. Next planning scope is AAC/M4A and supported metadata/chapters/existing artwork, not publication/jobs/UI by implication.

The initial independent T4 review returned two accepted P2 documentation findings; both are fixed in `50c8c34`. Independent `openai-codex/gpt-6.1-sol:medium` re-review confirmed both resolved with no new issues, verdict OK. Reviewer inspected source/contracts, committed diff and actual demo output; checks were worker-reported, with earlier independent parent focused-suite/compile confirmation. T4 draft PR: https://github.com/benregn/sound-shelf/pull/12. Human acceptance remains open. No branches were merged, no deployment occurred, and nothing publishes a master, marks an audiobook ready or starts the next scope.
