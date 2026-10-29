# Plan: staged AAC/M4A → verified private M4A candidate

Status: **A1–A4 implemented and independently approved, with required findings fixed.** Task results: [todo.md](todo.md). Final stacked document cleanup follows; operator handoff review remains pending. No merge is authorized.

## Goal and limits

Extend the ordinary MP3 preparation path so an owned staged AAC-in-M4A upload produces an owned, private, verified AAC-in-M4A candidate at -16 LUFS. Keep the staged source on success and failure. This completes only the local AAC candidate milestone, not backend spec B4 or an end-to-end import.

Use small clauses in the existing media/storage modules, one preparation implementation and the existing runner/probe. No format registry, generic pipeline, plugin framework, extra dependency, broad refactor or new module boundary. No Ash lifecycle/schema changes.

Explicitly defer optional metadata/series mapping, comprehensive source-tag/chapters/artwork preservation, supplied remote covers, HLS, publication/readiness/downloads, jobs/retries, HTTP endpoints and UI. Incidental FFmpeg tag copying is not a preservation guarantee. Unknown metadata keys remain rejected rather than silently accepted.

## Baseline and evidence

- Source committed HEAD: `b3ca98d4e3881f6aa66ef5f6305d5f9005ad78dc` (completed MP3 technical milestone).
- Planning worktree: `/Users/tomas/projects/sound-shelf-aac-plan`; branch: `plan/aac-m4a-candidate`.
- Both scope-specific document targets were absent. No changes were copied from another worktree.
- Read root/backend `AGENTS.md`, all four root `SPEC*.md`, [system design](../docs/system-design.md), [local media](../backend/docs/local-media.md), backend README/config/check aliases, media/storage/probe/allowlist/runner code, their tests and generated fixture support. Applied planning, Git, Elixir, interface-design and security skills.
- `Storage.stage_upload/3` already owns/copies/probes MP3 and AAC/M4A. `Probe` independently checks restricted autodetection and forced-demuxer results, the codec/container/brand, one audio stream and bounded structured results. Keep its allowlist unchanged: `.mp3`/MP3 and `.m4a`/AAC only, including the existing approved MPEG-4 brands.
- `Media.prepare_mp3/3` already resolves ownership, measures, encodes once, verifies full decode/duration/tags/loudness/peak, and cleans only its attempt. Its restrictions to MP3, fixed `candidate.mp3` allocation/cleanup, and hardcoded FFmpeg input/output arguments are the main changes needed. Candidate verification currently does not compare encoded sample rate/channel count with the source; add that small check to the shared verification path.
- Existing preparation tests use 12-second generated MP3s; `MediaFixtures.audio/3` supplies only a 0.3-second AAC probe tone, unsuitable as normalization evidence. Extend existing fixture support, not a second test framework.
- Historical MP3 measurements in local-media.md are evidence for MP3 only. **No tests, media generation, demo, application startup or database work ran during this planning task. No AAC normalization measurements or playback results are claimed.**

## Small internal contract

Rename the technical entry point to `Media.prepare_upload(reference, %{title: ..., author: ...}, opts \\ [])`. Update its current test/documentation callers; do not retain a compatibility wrapper or add a separate AAC orchestration function. There is no public client API at this boundary.

The source's freshly validated probe result determines MP3 versus AAC/M4A, never a caller-selected conversion option. Carry only the codec/container facts needed by the existing attempt context and small argument/verification clauses. Reuse the unchanged `%Media.Prepared{}` shape: owned relative candidate reference and bounded observations, no absolute paths/raw diagnostics. The `.mp3` or `.m4a` suffix identifies the output; no result catalogue is needed.

Keep metadata semantics exactly: only atom-keyed `title` and `author`, trimmed, nonblank, at most 512 characters; entered values override source title/artist. Verify the final container tags as `title` and `artist`. Entered metadata never relocates the owned reservation.

`Storage.allocate_candidate_attempt/2` and `discard_candidate_attempt/2` keep their signatures. Derive the fixed basename from the ownership-validated staged reference: `.upload.mp3` → `candidate.mp3`; `.upload.m4a` → `candidate.m4a`. Thread that name through the existing absent-path check and cleanup. Never accept an output filename/path option, trust returned absolute-path fields during deletion, glob candidates, or delete both possible names opportunistically.

## Preparation and verification

1. Resolve/revalidate the owned staged source; freshly probe its approved codec/container pair. Reject mismatches, unsupported formats, unsupported rates/layouts and invalid metadata before encoding.
2. Measure the source using the existing `loudnorm` report and decoded-duration observation, writing only to the null muxer.
3. Allocate an exclusive private attempt beneath the same reservation. Encode the selected audio stream once, with `-n`, explicit source sample rate and mono/stereo channel selection, entered tags and the format-specific encoder/muxer below. No compressed intermediate, extra audio encode, or artwork pass.
4. Strictly decode the whole candidate with `-xerror` and the existing diagnostic/measurement checks; probe it with the existing two-pass probe. Verify the expected codec/container/approved brand, source sample rate and channels, positive plausible decoded duration, entered tags, loudness and true peak. Return success only after all gates pass.
5. On failure retain the original safe reason and staged source; discard only this owned attempt's known candidate and empty directory. Leave other attempts, unexpected files, books and ownership evidence alone; retain existing safe cleanup logging.

### Defaults proposed for implementation

- **Unchanged normalization policy:** -16 LUFS integrated, `loudnorm` true-peak target -2 dBTP, measured linear mode with existing dynamic fallback; verified loudness within ±1 LU and encoded true peak ≤ -1 dBTP. Preserve existing filter defaults (including LRA), deadlines and output budgets.
- **Unchanged MP3:** `libmp3lame -q:a 2`, MP3 muxer, existing supported rates and mono/stereo policy. Existing MP3 regression assertions remain, apart from the entry-point rename and the intentionally replaced AAC-rejection case.
- **Proposed AAC:** FFmpeg's native `aac`, `-profile:a aac_low`, `-b:a 64k` for mono / `128k` for stereo, `-f ipod` into `candidate.m4a`. These are requested bitrates; native AAC may cap them at low sample rates without changing the rate/layout. Record that behavior in low-rate evidence. No encoder tuning, format picker, `faststart` requirement or new dependency. Keep normal M4A priming/edit-list behavior, not timestamp hacks or disabling edit lists to force test equality.
- **Rates/layouts:** continue supporting only mono and stereo, without downmix/upmix. For AAC preserve native-encoder-supported rates: 7,350; 8,000; 11,025; 12,000; 16,000; 22,050; 24,000; 32,000; 44,100; 48,000; 64,000; 88,200; 96,000 Hz. Reject others rather than selecting a different output rate. Within this mono/stereo scope the existing channel count determines the supported layout; no generalized layout schema is needed. Probe the candidate to confirm it was actually preserved.
- **Duration:** keep MP3's `max(0.25 s, 0.005 × decoded_source_seconds)`. Proposed AAC bound: `max(0.25 s, 0.005 × decoded_source_seconds, 2048 / source_sample_rate)` to allow at most two AAC-LC frames of fixed framing/priming/padding discrepancy. The frame allowance matters only at the lowest rates; it does not grow with recording length. Compare decoded audio, never trust advertised container duration as completeness proof. AAC tests must not require exact source/candidate equality.

These AAC choices are **proposals, not observed quality or tolerance results**. Validate them with focused real-media tests before finalizing. In particular, compare decoded-duration observations with independent decoded-sample accounting on a non-frame-aligned fixture so edit-list timestamps cannot masquerade as decoded length. Keep the existing duration mechanism if correct; make only a fixture-proven local correction if necessary. Do not widen loudness/peak/duration gates merely to get green; report evidence and request approval for a policy change.

Upstream references supporting the choices, not runtime evidence: [native AAC options](https://ffmpeg.org/ffmpeg-codecs.html#aac), [8.1.1 native encoder and frame handling](https://github.com/FFmpeg/FFmpeg/blob/n8.1.1/libavcodec/aacenc.c), [native sample-rate table](https://github.com/FFmpeg/FFmpeg/blob/n8.1.1/libavcodec/mpeg4audio_sample_rates.h), [M4A/ipod muxer and edit lists](https://github.com/FFmpeg/FFmpeg/blob/n8.1.1/libavformat/movenc.c). Confirm installed tool capabilities during implementation; do not silently substitute an encoder.

### Safeguards on every pass

Untrusted media must not read unrelated local files, fetch remote resources, overwrite another book or exhaust unbounded subprocess resources. The trusted boundary remains server-owned references/settings; neither technical options nor executable overrides become client inputs.

- Retain argument arrays/no shell, null stdin, finite per-invocation runner time/output limits and safe error results. Measurement, encode and verification each keep their six-hour deadline; each probe invocation keeps its own 30-second budget. They are not total preparation deadlines. Keep the documented direct-child/process-tree and same-UID limitations; no new sandbox claim or runner redesign.
- Every FFmpeg input pass (source measurement, source encode, candidate verification) uses `-protocol_whitelist file` and forced `-f mp3` or `-f mov`, before `-i`. Every MOV input additionally has **`-enable_drefs 0 -use_absolute_path 0`**, also before `-i`. File-only protocols alone do not prevent external local references.
- Source and candidate FFprobe passes retain restricted autodetection (`-format_whitelist` for the one approved demuxer), forced-demuxer validation, file-only protocols and MOV external-reference restrictions on **both** invocations. Keep existing rejection of skipped external tracks. No HLS/concat autodetection, HTTP/HTTPS protocols or additional upload pairs.
- Use the same restrictions for independent test/evidence probes and decodes. Deliberately unrestricted positive controls are confined to generated test fixtures and test-owned sentinels/listeners, never private services or real uploads.
- Preserve 0700 owned directories/attempts, private candidate access (0600 file mode as in the existing path), absent fixed output names, marker/root/symlink checks and nonrecursive cleanup. This is not publication or a readiness proof.

## Focused tests and evidence

Extend `MediaFixtures` and `master_test.exs`; reuse existing invocation wrappers and external-reference fixture. Avoid an exhaustive fault/race/syscall matrix.

- Common success: measurable mono 44.1 kHz and stereo 48 kHz AAC/M4A signals long enough for loudness (about 12 seconds), source title/artist overridden by entered Unicode/punctuation tags, independent codec/brand/rate/channels/decode/loudness checks, private relative candidate, staged bytes unchanged. Recorded arguments prove measure → exactly one AAC encode → verification, no lossy intermediate, and isolation flags on every input pass.
- AAC timing: a non-frame-aligned duration and a low supported rate (e.g. 8 kHz) exercise priming/edit-list/end padding and the bounded frame allowance; retain the same loudness/peak gates. No exhaustive sample-rate matrix. Add a narrow rate/channel-mismatch verification control rather than trusting encode options alone.
- Credible failures: silent/unmeasurable AAC, failed/timed-out encode, corrupt or substantially shortened yet decodable M4A candidate, wrong entered tags. Assert the intended gate is reached, source retention, and owned-only cleanup; rely on existing shared MP3/runner tests for the remaining failure catalogue.
- Isolation: real MOV external-reference attempts at measurement, encode and candidate verification (substitute after a valid staging/probe so later passes truly execute), with a test-owned FIFO and positive control. Retain/prove no contact to a test-owned ephemeral loopback listener for a disguised playlist, and existing probe rejection of ALAC/M4A, QuickTime-branded MOV, renamed MP3 and playlist wrappers. Add the missing raw ADTS AAC renamed `.m4a` rejection; do not duplicate every probe test.
- Run unchanged-behavior MP3 regressions and the full backend gates. Record actual tool versions, generated-media observations, measured duration/loudness/peak/tags and invocation count in local-media.md. A representative authorized local recording/playback is additional evidence only if supplied; record any gap honestly. Never label generated-signal checks or a private candidate as end-to-end import/publication/download verification.

## Ordered work and parallel boundaries

**A1 → A2 → A3 → A4**, detailed in [todo.md](todo.md): owned M4A allocation/cleanup; shared preparation with common AAC success; focused framing/failure/isolation coverage; documentation and full gates. Checkpoint after A2; stop for operator review at the end.

There is no dependency on the read-only library, jobs or future publication. Inspection of library branch `library-l4-details` at `4b85c85` showed committed changes to resource read tests/action, Cinder assets/config/dependencies, index components/routes/tests; active work adds detail LiveView/tests and edits index/routes. Do not touch `library/audiobook.ex`, library tests, web resources/routes/components, assets, `mix.exs` or `mix.lock` in this milestone.

**Concrete shared file:** library L5 plans a usage section in `backend/README.md`; A4 changes only the media-documentation pointer there. Coordinate/serialize those small hunks at integration. `backend/docs/local-media.md` and the media/storage/test files are excluded from the library plan. Library L2 changes `backend/config/config.exs`; AAC needs **no config changes**, including runtime/test/dev config. Root README/spec/design files need no edits. The operator relocated these documents to `tasks/plan.md` and `tasks/todo.md` in this worktree. Keep the library worktree's task files untouched; a final stacked cleanup branch will remove our two documents after completion.

Worktrees still share Postgres and ports. Later checks must use a unique `MIX_TEST_PARTITION` (proposed `aacm4acandidate`, confirm unused); `mix test` runs `ash.setup`, even for technical media tests. Never reset/seed the shared development database or another partition. No server/browser demo is needed here. Tests set `server: false`; if a later separately authorized server is needed, confirm an unused `PORT` and independent database first. Use existing test-owned port-0 listeners for isolation tests, not new runtime infrastructure.

## Approval and finish

The operator approved the renamed internal API, native AAC-LC 64k/128k defaults and proposed bounded AAC duration allowance. Remaining uncertainty is empirical AAC framing/measurement behavior, not a reason to build abstractions. Stop if the installed toolchain cannot preserve a supported rate/layout or satisfy the safeguards/verification policy; do not add dependencies or weaken policy silently.

Planning completion means both documents were checked for scope, dependencies, acceptance criteria, paths and consistency. It does not mean any implementation task or media verification passed.
