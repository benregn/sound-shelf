# Tasks: Staged upload to verified MP3 candidate

Status: T1 and Checkpoint A complete, including independent Codex review (no findings). T2 is implemented on `feat/mp3-t2-candidate`: the Storage candidate-attempt portion and the Media preparation portion are both committed with observed evidence. The independent T2 review returned one accepted P2 finding about metadata keys; fixed in `e63152b` and independently re-reviewed by Codex with verdict OK, no remaining findings. T2 is accepted (stacked draft PR #9). T3 implementation is next; T4 remains pending. Each task uses a stacked branch, MiniMax implementation, and Codex review before advancing.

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

**Acceptance criteria:**

- [ ] Success requires expected codec/container, nonzero source-relative duration, strict full decoding, requested title/author, integrated loudness within the approved tolerance and acceptable encoded true peak. Generated mono/stereo fixtures pass; known-corrupt and deliberately shortened-but-decodable fixtures fail the appropriate checks. Verification describes the supplied recording, not book completeness.
- [ ] Nonzero exit, timeout, malformed/non-finite measurement and silent/unmeasurable audio return bounded safe errors, never success/raw diagnostics. Failure retains the source; refused/failed candidate cleanup cannot replace the primary error, affect another book or launch another encode. A small representative test set is enough; reuse runner regressions instead of duplicating all of them.
- [ ] The new processing commands demonstrably respect local-input restrictions using existing hostile-fixture/sentinel patterns, including a disguised playlist/concat control. Trusted test invocations may exercise controls directly; no public arbitrary-path or skip-validation option is added. Return only the owned relative candidate reference and bounded observations; no database state or published path changes.

**Verification:**

- [ ] `mix test test/sound_shelf/media/master_test.exs test/sound_shelf/media/probe_test.exs test/sound_shelf/storage_test.exs`
- [ ] `mix compile --warnings-as-errors`
- [ ] Independently measure/decode output. Confirm duration catches a decodable truncation and a real isolation positive control can reach its test-owned sentinel when restrictions are deliberately absent.
- [ ] Inspect error/log output for raw diagnostics/private paths and ensure tests register cleanup for any spawned child before failure-prone assertions.

**Dependencies:** T2.

**Likely files:**

- `backend/lib/sound_shelf/media.ex`
- `backend/test/sound_shelf/media/master_test.exs`
- `backend/test/support/media_fixtures.ex`
- `backend/lib/sound_shelf/storage.ex` only for a demonstrated candidate-cleanup issue

**Scope:** Medium; up to four primary files. Split integrity and normalization/failure verification into separate reviewable increments if needed; do not invent a verification framework.

## Checkpoint B — Verified MP3 preparation

- [ ] T2/T3 pass with real FFmpeg/FFprobe; candidate success is not mocked.
- [ ] Real corruption/truncation and focused isolation/failure regressions pass.
- [ ] `mix compile --warnings-as-errors`, `mix assets.build`, `mix ci` pass.
- [ ] No source deletion, publication, ready transition, remote fetching, extra dependency or generic infrastructure has appeared.

## T4 — Demonstrate and document the technical slice

**Description:** Exercise staging through verified preparation and record a short, reproducible handoff. This is a technical demo, not an import UI or durable-job milestone.

**Acceptance criteria:**

- [ ] Generated mono/stereo MP3s run through staging → preparation → verified result with sources still present and private candidates independently probeable/decodable. Add a single integration regression only if the preceding tests do not already cover this complete path; avoid duplicate suites.
- [ ] Record versions, settings, source/output durations, measured loudness/peak, title/author precedence, relevant failures and the internal usage example. If an authorized representative local MP3 is available, inspect/play its candidate; otherwise explicitly report the real-recording/playback gap without blocking automated generated-media evidence or claiming it happened.
- [ ] Final self-review confirms simple code, unchanged safeguards/gates, no secrets and honest scope. AAC/preservation, publication/jobs/downloads/HLS/browser checks remain deferred; this slice is not marked as completing whole backend acceptance cases.

**Verification:**

- [ ] `mix test test/sound_shelf/storage_test.exs test/sound_shelf/media/probe_test.exs test/sound_shelf/media/master_test.exs --seed 812347`
- [ ] Repeat the same mixed suite with `--seed 764542` to check async isolation.
- [ ] `mix compile --warnings-as-errors && mix assets.build && mix ci`
- [ ] Inspect the demo output directly. Record only secret-free summaries, not media, absolute private paths or authenticated data.

**Dependencies:** T3 and checkpoint B.

**Likely files:**

- `backend/docs/local-media.md`
- `backend/test/sound_shelf/media/master_test.exs` only for a missing integration regression
- `backend/README.md` only for a necessary configuration key/default
- `backend/config/runtime.exs` only for minimal timeout configuration if not already wired during preparation

**Scope:** Small/medium; up to four primary files. No architecture document or new evidence subsystem is needed for ordinary media defaults.

## Checkpoint C — Human acceptance and stop

- [ ] Relevant automated checks pass with observed evidence and explicit manual gaps.
- [ ] Human reviews this technical milestone.
- [ ] Stop here. Next planning scope is AAC/M4A and supported metadata/chapters/existing artwork, not publication/jobs/UI by implication.
