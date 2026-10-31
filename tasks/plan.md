# Plan: durable local uploads

Planning only, revised after supervisor review to make existing-input preservation a prerequisite for original cleanup. Baseline: `9c27b17`, branch `plan/durable-local-upload`. No previous `tasks/plan.md` or `tasks/todo.md` existed; the last baseline commit removed completed tasks. No implementation, dependency installation, database changes, runtime tests, or browser verification were performed for this plan.

> Operator reminder: "Make sure the implementation is scoped according to the fact that this is personal hobby software -- simple solutions are way better than handling all possible edge cases in the universe."

## Outcome and scope

Deliver a small working local path: explicitly approve one MP3/M4A upload, durably stage it, commit one Audiobook and one runnable job together, process independently of the browser, publish an owned verified master, show ordinary failures/retry, and download by audiobook ID. Reuse the completed read-only library and existing preparation; do not regenerate either.

**M1 is a useful durable-upload core, not completion of the entire approved backend/web specs.** It includes title/author precedence, supplied optional tags, supported existing metadata/chapters and practical existing artwork preservation, durable execution, retries, publication, source cleanup, upload form, detail status/retry, and download. Existing-input preservation tasks P1/P2/P3 are prerequisites inside M1, before any worker can automatically delete successful uploaded originals and before usable-upload completion. Remote supplied covers remain M3 because M1 exposes no cover URL. Broader library live updates and HLS/client workflows remain separately named work; cosmetic polish follows the working path. A partial-milestone label or form warning does not authorize information loss.

No ImportRequest, incoming-file resource, file catalogue, generic pipeline/registry, processing checkpoint engine, reconciliation service, cleanup scheduler, accounts, deletion, extension changes, HLS endpoint, or UI redesign. Occasional owned leftovers and documented rare-crash intervention are acceptable. Do not edit `docs/system-design.md` to record these track decisions.

## HLS coordination, before starting

**Coordination gate resolved by the operator's merged main (`6611f20`).** The initial FFmpeg-first feasibility led to an approved small standalone Req client with the locked HLS parser, not remote FFmpeg fetching or a custom transport. `SoundShelf.HLS.acquire(reservation, playlist_url, root: root)` returns `{:ok, %{audiobook_id: id, storage_directory: directory, source_path: relative_path}}` or a safe error. It is DB/job/endpoint-free and stream-copies supported MP3/AAC MPEG-TS into an owned source attempt. Completed ENDLIST media playlists and one optional identity AES-128 key with explicit IV are supported; masters/variants, live streams, key rotation, implicit IVs, maps, byte ranges and discontinuities remain unsupported. Main documents approved real-source evidence and deliberately uses ordinary HTTPS/443/no-userinfo Req TLS, without host allowlisting, DNS pinning or redirects. The operator withdrew the earlier generic connection-time address policy; do not reintroduce it or restart resolved feasibility. Source-details URLs remain metadata only; do not scrape or forward browser credentials.

This track owns resource/migration work and later shared Storage/Media changes. Do not add speculative `:hls`, playlist columns, actions, or conditional constraints in M1. Only after the HLS operator go and **both M1 and authorized standalone acquisition** pass their checkpoints, coordinate the distinct playlist URL/acquisition kind, HLS persistence/acceptance and the single worker's source-kind branch together. HLS may need to acquire an owned recording on an incomplete rerun; uploads must retain their existing source. Both then call the same `Media.prepare_source` and publication path. Published-master verification must precede either reacquisition or preparation. HLS acquisition/endpoint exposure must not ship ahead of this integration.

## Current evidence and gaps

Read repository/root/backend instructions, planning/Ash/Phoenix/PhoenixTest guidance, root/backend READMEs, `SPEC.md`, `SPEC-audiobook-backend.md`, `SPEC-web-library.md`, and `backend/docs/local-media.md`, together with current implementation/config/migrations/tests.

- `Storage.stage_upload/3` already reserves a UUIDv7 and v2 ownership marker, copies with the byte cap, validates MP3/AAC containers, syncs a private source and returns exactly `audiobook_id`, `storage_directory`, `source_path`. Allocation/completion/resolution/targeted cleanup already support neutral local producers. Do not rebuild this milestone.
- `Media.prepare_source/3` already resolves, measures, encodes once, verifies, cleans failed candidates, and retains input. Its `Prepared` result is private, not a published master. Metadata currently accepts **exactly** title/author. `encode_arguments` explicitly maps only `0:a:0`, so attached image streams are not mapped into the candidate. This does **not** establish that all global tags/chapters are lost: FFmpeg may preserve some by default, and no experiment was run. Supported preservation still needs explicit implementation/verification before original cleanup. Verification is private today; there is no publication, rerun verification API, or activity callback at its verification boundary.
- `Library.Audiobook` already owns processing/failed/ready, immutable accepted metadata, private lifecycle arguments, atomic persisted-state guards, bounded reads and unique directory/master identities. Today acceptance trusts ordinary `upload_path`/directory input, generates a different default ID from Storage, inserts no job, and `mark_ready` clears the upload reference too early. Retry only changes state.
- The original migration has six useful checks, but no upload-path canonical check or state/kind/activity membership checks. Do not replace it or reset data. Existing database tests deliberately assert the old six-check list and absence of artwork; update those expectations only with the corresponding new behavior.
- Oban **2.24.2**, Ash **3.37.2**, AshPostgres **2.15.2**, AshStateMachine **0.3.0**, LiveView **1.2.13**, PhoenixTest **0.13.1** are already locked. Oban has no migration/config/supervised instance yet. No dependency addition/upgrade is needed.
- `/audiobooks` and `/audiobooks/:id` already implement a bounded Cinder list and escaped saved-state detail, deliberately without job truth, mutations or downloads. Preserve pagination, not-found/error handling, escaping and responsive styles.
- Existing `MediaFixtures`, async temporary-directory storage/media tests, DataCase/ConnCase, Ash generators and PhoenixTest journeys are the starting points. Generator paths are synthetic and currently call real acceptance; adapt them when private staged references/jobs are introduced instead of inventing a parallel fixture framework.

The documented prior media observations are baseline evidence only; they are not evidence that this new end-to-end path works. Dependencies are not installed in this worktree, so framework design below is grounded in versioned official docs, not local execution.

## M1 implementation contracts

### Acceptance and persistence

1. The trusted LiveView upload-consumption callback receives Phoenix's temporary path and original filename; neither a form field nor a JSON parameter can supply technical paths/options. Validate metadata/unknown fields before expensive staging. File selection alone never accepts anything.
2. Stage with existing `Storage.stage_upload/3` **outside a database transaction**, and do not return from the consume callback until the durable copy is complete. Do not put media encoding in a request/LiveView. The completed neutral reference is passed through a **private** `staged_source` argument to the existing regular create action `accept_upload`; only approved metadata is ordinary accepted input.
3. The action sets record `id` to the reservation's `audiobook_id`, and sets directory/`upload_path` from the reference, never from client params. Keep the existing upload-only database column `upload_path` in M1; reconstruct `%{audiobook_id: book.id, storage_directory: book.storage_directory, source_path: book.upload_path}` at the technical boundary. Do not invent a second stored source map/format. The later HLS integration chooses the necessary neutral column rename then.
4. An action-owned change installs an `after_action` hook that uses `Oban.insert` with the **same SoundShelf.Repo transaction**. Explicitly keep acceptance transactional. On insertion error or unexpected uniqueness conflict, return an action error and roll back the record; never enqueue in `after_transaction`. Job args contain only `audiobook_id`.
5. After a **known rejected/rolled-back** acceptance, the action's `after_transaction` hook attempts existing checked source cleanup then empty-reservation cleanup. Never clean an already-accepted identity: check for a committed record with that generated ID before deleting, including duplicate-ID rejection. If commit/lookup outcome is uncertain, retain files, report unknown acceptance and direct the user to the library; do not automatically replay. No persistent receipt/idempotency subsystem.
6. `mark_ready` sets master, clears activity/audio error and retains `upload_path`. A separate private, atomic ready-only `clear_upload_source` action clears it after checked deletion or owned-already-absent confirmation. Failed/processing rows retain it. All persistent writes remain Ash actions; workers/technical helpers never write audiobook rows directly.

Add a clean forward migration/snapshot for upload-path canonicality and state/kind/activity membership, keeping existing uniqueness, retained-upload and ready-master checks. Do not pretend SQL proves filesystem verification. No new persistent stage, job FK, import history or proof catalogue is needed. Existing rows are preserved and **not auto-enqueued/adopted**: synthetic/legacy paths or mismatched owner IDs need operator inspection, not a migration that manufactures ownership. Revisit data assumptions before tightening constraints on a real database.

### Preservation prerequisite, not a retention subsystem

Collection preservation (`SPEC.md`) and the supported metadata/chapters/practical existing-artwork requirements (`SPEC-audiobook-backend.md`) precede successful original-source deletion. Execute U1–U3 as private technical foundations, then P1 → P2 → P3a → P3b and Checkpoint P **before U4–U6b and new real-upload exposure**. U6 is not a plain-audio cleanup worker that ships first: it depends on this preservation checkpoint. No retained-original-until-later mode, persistent retention flag, runtime feature gate, sweep or new model is selected. Such an alternative would require explicit operator approval.

Use generated/decorated MP3/M4A fixtures with measurable audio, a supported existing tag, supported chapters and a supported attached image. Verify the final master preserves those source parts, with entered title/author taking precedence, source-compatible container/layout, normalized/decodable audio and exactly one lossy audio encode. P tasks establish shared candidate/rerun checks; U6 proves these checks succeed **before** checked original deletion. A supported-content verification mismatch fails before ready and keeps the source. A genuine practical unsupported-artwork case may retain usable audio with a separate warning under the approved best-effort artwork policy; this is not permission to omit support for the ordinary decorated fixtures. If that distinction needs a new preservation policy, stop and ask rather than silently weakening it.

### One end-to-end worker

`SoundShelf.Library.ImportWorker` is a straightforward Oban worker, `queue: :imports`, `max_attempts: 3` (three total attempts, not three retries). Production/development run **one application instance consuming this queue**, `imports: 1`; Basic-engine limits are per node, not global. Use ordinary Oban backoff. No stage jobs or custom attempt counters.

Normal execution:

1. Reload the Audiobook by ID. A failed item is not started except through the guarded manual-retry action. A ready item never re-encodes: resolve its owned published master, attempt only pending targeted cleanup, and finish successfully; if its master is unavailable, retain any remaining source and log/report unavailability without reacquiring or changing ready into processing.
2. For processing, first ask Storage for the deterministic expected master in the reserved directory, even if `master_path` has not yet committed. If present, revalidate ownership and use Media's shared full verification against retained source + immutable metadata. A valid master goes directly to `mark_ready`; no encode. Existing invalid/foreign/symlink output is an actionable failure, never overwritten, deleted or silently accepted.
3. If absent, resolve the upload's retained source, record preparing, call the P1–P3-extended `Media.prepare_source` with approved metadata, record verifying immediately before its real verification via one trusted per-call callback, persist any practical artwork warning through its Ash action, publish the preservation-verified candidate, then `mark_ready`. The callback is a narrow activity notification, not a configurable pipeline; propagate action failure and clean only the candidate.
4. With Checkpoint P implemented and preservation included in final-master verification, only after ready commits best-effort cleanup the known candidate attempt and source. Clear the reference only on source cleanup success/confirmed absence. A refused cleanup or failed clear action emits a bounded warning and returns **job success**. No whole-import retry after ready. Partial deletion with a nonempty source directory can conservatively keep the reference/warning.

Preparation continues cleaning failed candidates and retaining input. If publication/ready persistence fails, leave the source and any published master; the next ordinary rerun checks/reuses it. No scanning/adopting abandoned attempt directories. A rare crash may leave candidates; do not add a sweep.

### Safe publication and rerun verification

Extend existing Storage/Media, not a new storage system:

- Storage alone derives a sanitized master basename from immutable title, under the already-reserved directory, with source-derived `.mp3`/`.m4a`. Directory collision suffixes remain stable on retry; series never creates a path level.
- Validate marker ID, private owned ancestors, generated candidate shape, regular file/no symlinks, matching book and format, and checked chmod/file-sync/close before exposing a master. Candidate and destination are on the same filesystem.
- Use exclusive same-filesystem **hard-link publication** (`File.ln/2`) of the fully verified candidate, then checked directory sync; remove the candidate link only through targeted cleanup. This atomically creates the final name without overwriting another file. Plain `File.rename/2` can replace an existing destination and must not be used as a no-clobber primitive. Unsupported hard links fail safely; do not fall back to copying into the published filename. This is an atomic-publication implementation choice, not a claim that filesystem and DB commit together.
- On `:eexist`, return an existing-master result and verify/reuse it, not success based on existence alone. On a post-link sync/DB error, retain the master for revalidation on the next attempt. Do not blindly delete it during error cleanup.
- Expose a narrow Media verification operation reusing the existing codec/layout/tag/full-decode/duration/loudness/peak checks and the P1–P3 supported tag/chapter/artwork checks. Processing reruns must not accept an audio-only published master when supported source artwork/chapters/tags are missing. On a processing rerun the source still exists: decode/measure it for the duration/layout baseline, check the master without allocating a candidate or encoding. Reuse current tolerances (-16 LUFS ±1 LU, peak ≤ -1 dBTP, decoded-duration bound including AAC framing allowance). It returns safe observations/errors, no persistent change.
- A ready duplicate execution may have no source because cleanup succeeded. Ready is already the committed verification decision: perform checked master resolution and pending cleanup only, never demand a deleted source or fall back to encode. Download checks readability/ownership, not another full decode per request.

Keep current bounded runner/probe restrictions and the documented direct-child (not guaranteed process-tree) termination boundary. Current preparation is three separate six-hour invocations, plus short probes, not a six-hour total. Proposed configurable whole-worker timeout: **20 hours** for upload M1, leaving margin over the normal ≤18-hour preparation path and shorter rerun verification. Configure standard Oban Lifeline conservatively at **24 hours**, beyond the worker deadline, rather than its unsafe-for-this-workload one-hour default. It is time-based, not proof that a worker died; single consumer and manual intervention remain assumptions. Do not promise all hard crashes self-repair. No application cleanup/reconciliation timer is added.

### Failure and retry truth

Return only safe reason codes from normal worker failures; rescue unexpected ordinary exceptions at the worker boundary into a fixed internal-error reason rather than persisting raw paths/changesets. Runner timeouts already return safe errors. Oban owns retry scheduling.

A tiny synchronous Oban job-exception event adapter, filtered to this worker/queue, invokes Ash actions **after Oban records the job outcome**. On retryable failure, record a bounded safe `last_error` and clear activity while keeping processing; on `state: :discard`, call guarded `mark_failed`. This also covers ordinary Oban timeout/exception exhaustion without a custom recovery loop, and avoids exposing manual retry while the old job is still executing. Never format raw telemetry exception/stacktrace/args into UI/log diagnostics. If this short persistence fails, warn; rare stranded processing is operator intervention, not a promised repair service. Ready state guards prevent a late error from downgrading success.

Manual `retry` remains an atomic persisted failed → processing transition, with an atomic-compatible `after_action` job hook. Use active-job uniqueness on worker/queue/`audiobook_id`, `period: :infinity`, explicit incomplete states for locked Oban (including its available/scheduled/executing/retryable/suspended states). Detect `conflict?` and roll back the transition. The persisted state guard is the concurrency defence for two simultaneous retries; Oban uniqueness is defence-in-depth, not a universal execution lock. Each accepted manual retry inserts a fresh job with three total automatic attempts; no arbitrary retry limit across deliberate user approvals and no raw `Oban.retry_job` UI.

For status, a small read-only generic Ash action may query Oban.Job (no new Ash job resource) and return transient execution information for an ID. Ready/failed resource state wins. For processing, executing + activity means acquiring/preparing/verifying; available means queued; retryable/scheduled means retry wait (or scheduled queue wait as appropriate); no active job means not running/operator attention. Do not infer a running worker from activity alone. Query active jobs before historical ones, tolerate pruned history, and disclose a brief polling/acknowledgement delay rather than invent progress percentages.

### Minimum usable web integration

Included in M1:

- Add `/imports/new` as a **single local-upload form only**. Required title/author, optional series/source-details URL, with supported existing tags/chapters/artwork preservation already implemented before this form is exposed. Document concrete supported mappings and practical limitations; do not use a generic warning to waive preservation. Do not accept a remote cover URL until M3 is implemented. Guidance/accept list comes from `UploadFormats.all`; one file, configured cap (default 1 GiB), actual content validation still authoritative.
- Explicit submit, labeled errors, pending submit disable/server guard, retained editable metadata on rejection, reselect-file notice when consumed, and uncertain-acceptance text linking to library. Preserve CSRF/origin/session/security-header behavior. Selecting/transferring bytes does not start a job. No extra multipart/JSON API is required for this personal local path.
- Add a link from existing library to the form. Enhance existing detail with simple connected-LiveView polling (proposed 2 seconds while processing), safe actionable audio error, a separate practical existing-artwork warning, failed-only retry, ready-only download, and accessible status announcements. Reconnect reloads domain/job data; stop polling on ready/failed. No PubSub event framework is needed.
- Backend-owned `GET /audiobooks/:id/download` calls an Ash read/access action and checked Storage master resolution. Never accept a path parameter/query, technical options or an arbitrary URL. Unknown/malformed IDs → 404; non-ready → 409; missing/unreadable owned ready master → actionable 503/unavailable response with no successful empty body. Return correct MP3/M4A media type and a safe bounded attachment filename. Storage remains outside static serving. Ordinary checked helpers are sufficient within the existing same-UID threat model.

Separate web-library follow-up: live Cinder list refresh, richer queue labels across the list, HLS form, and supplied-cover input/display once M3 is supported. Existing-artwork warnings are already part of M1. Preserve the existing truthful saved-state list in M1; it must not imply active processing from stale activity. No search/filter redesign, accounts, cataloguing or metadata editing.

## Ordered work and checkpoints

Detailed acceptance criteria, commands, files and dependencies are in [todo.md](todo.md).

1. U1: retain upload references through ready; guarded cleanup/error actions and forward constraints.
2. U2: checked deterministic master publication/resolution.
3. U3: reuse existing verification for published-master reruns and real activity boundary (private technical proof only).
   P1 → P2 → P3a → P3b: supported existing tags/chapters/practical artwork and shared verification; pass Checkpoint P before automatic original cleanup or real-upload exposure.
4. U4: initialize/supervise/configure existing Oban dependency after Checkpoint P.
5. U5: accept trusted staged identity with rejection cleanup (foundation only; not newly exposed).
6. U6: preservation-aware upload worker; prove final supported content survives before original cleanup, including on a published-master rerun.
   U6b: transactionally enqueue on acceptance once the real worker exists; no undefined/stub worker.
7. U7: persist ordinary retry/exhaustion from actual Oban outcomes.
8. U8: transactional guarded manual retry, including concurrent/conflict tests.
9. U9: read truthful transient execution status.
10. U10: Ash master-access operation with owned resolution.
11. U11: safe ID-based download route.
12. U12: explicit single-upload approval form and navigation.
13. U13: detail live status/retry/download integration.
14. U14: focused end-to-end evidence and short operating instructions.

Checkpoints after U1–U3 (private reuse/publication foundation), P1–P3b (preservation prerequisite, Checkpoint P), U4–U6b (first preservation-aware durable domain upload), U7–U9 (ordinary failure/retry truth), U10–U11 (exportable master), U12–U14 (usable browser core). Preservation is a prerequisite for this core, not a follow-up after cleanup. Review before proceeding to remote covers/HLS/library follow-ups; do not expand M1 into every optional-media edge case.

## Existing-input preservation inside M1, before worker cleanup

### P1–P3 — metadata, chapters and practical existing artwork (shared preparation, upload-track ownership)

- P1: Extend exact metadata contract with supplied optional series/source-details mapping. Proposed straightforward mapping to verify: title→title, author→artist, series→album, source URL→comment; preserve other supported input tags using explicit mapping with supplied values overriding. Do not silently ignore supplied values today or promise universal tag portability. Store approved metadata unchanged in DB; document container-specific mappings with fixture evidence.
- P2: Preserve existing chapter times/titles with explicit `-map_chapters`, verify supported MP3/M4A chapter round-trips/duration order, retain no chapter table, infer nothing from HLS segments. Reuse `MediaFixtures.decorated` but extend to a measurable-duration signal rather than using its one-second tone as normalization evidence.
- P3: Copy supported existing attached artwork in the one audio encode (`-c:v copy` where supported), verify artwork survives and audio encode count stays one. A practical unsupported-artwork case records a safe cover warning without invalidating audio. Add only the minimal nullable cover warning field/action with this work; remote cover URL/path fields wait for M3.

P1/P2/P3 are ordered immediately after U3 and before U4/U6, not after Checkpoint E. P3 is split into its warning action/migration (P3a) and practical image mapping/verification (P3b). Until Checkpoint P passes, only generated private technical proofs run; no real-upload cleanup or usable-upload completion is enabled. Supported fixture preservation loss is a failed verification, not a cover warning. Practical unsupported-artwork warning behavior remains best-effort per spec, without a universal image/codec matrix.

## Approved follow-ups, explicitly not complete at M1

### M3 — supplied cover URL (required approved capability, separate small milestone)

1. Add only the necessary nullable cover URL/path/error attributes, immutable acceptance input and private warning/result action, forward migration/snapshot and constraint/action tests.
2. The operator approved a small Req-based supplied-cover helper for personal hobby use. Use normal TLS verification, HTTPS/credential/obvious private-literal checks at each of at most three manual redirects, a 10 MiB accumulated body cap, finite per-phase timeouts with a nominal 30-second between-hop budget, basic JPEG/PNG checks, and checked private adjacent storage. An in-flight hop can exceed the nominal budget. Ordinary Req DNS resolution is not connection-pinned SSRF/rebinding protection; basic image checks are not hardened decoding or aggregate-memory isolation. These are explicitly accepted cover-only limits, not claims that the earlier stronger profile was satisfied. No custom Mint transport/decoder/sandbox framework. Follow the approved personal-use cover profile in the backend spec; HLS uses its separately approved ordinary-HTTPS Req producer policy from main; cover approval does not select a different HLS transport.
3. Integrate supplied-cover replacement in the existing encode, or bounded audio stream-copy remux if necessary, never a second lossy audio encode. On image/embed failure retain verified usable audio, existing artwork where practical and any valid downloaded image; record separate cover warning, consume no audio retries. Verify final remux before publication and update rerun checks accordingly.
4. Add cover field and separate ready-warning/detail presentation, PhoenixTest and browser checks. No cover input is exposed earlier than backend support.

Cover-fetch B9 security coverage is required for M3 even though HLS acceptance remains deferred. No private URL/content is needed for planning/tests.

### Coordinated HLS integration and remaining library

After the HLS feasibility operator go, M1 + authorized standalone acquisition, first agree the concrete acquisition result interface. Then make small resource/migration + acceptance/job tests (playlist, :hls and source-specific retained-source constraints; neutralize the upload-only column only when needed), followed by worker branch/acquisition failure/cleanup integration tests, followed by protected HLS API/web acceptance and installed-client verification. Split each along the same ≤5-primary-file rule; no endpoint before transactional persistence/worker support. This is an integration milestone, not a task assigned to the sibling's standalone producer.

Finish the separate web-library list live refresh/queue labels and cover/HLS journeys without replacing the working read-only library. The extension JSON request protections and installed Chrome behavior are later client/integration deliverables, not claimed by upload CSRF tests.

## Spec coverage at the core checkpoint

- B1/B3 cover upload acceptance/staging only; B2/B6/B7 cover the upload execution, ownership, download and retry path. HLS parts remain at H1–H3.
- M1 includes upload B4's supported metadata/chapter preservation and B5's practical existing-artwork behavior through prerequisite P1–P3 and final-master-before-cleanup evidence. Full B4 still needs HLS evidence; B5's supplied remote covers remain C1–C4. Existing media-security/limit coverage plus new upload tests address local B10, not remote fetch B9.
- Web CSRF/origin protections address upload mutations; extension JSON/header/CORS B8 and HLS's approved ordinary-HTTPS B9 remain their named integration milestones. Covers use the separately approved personal-use Req profile, not HLS's connection-pinned policy.
- W2, upload-detail portions of W3/W4, W5 and download portions of W6/W7 are core targets. W1, live list behavior, remote supplied covers and cross-client journeys remain H/C/L follow-ups. Do not mark an entire numbered case complete from partial-path evidence.

## Verification strategy and limits

Implementation commands run from `backend/`, with an implementation-owned partition such as `MIX_TEST_PARTITION=_upload_cEWbsB`. This maps to `sound_shelf_test_upload_cEWbsB`, not the shared default/dev DB. The test alias runs `ash.setup`; obtain permission before any needed local service changes. Do not run `mix setup`, resets/drops, or production migrations as a verification shortcut.

Reuse async isolated real-media tests with `@moduletag :tmp_dir` and per-call root/options. Database/job tests use Sandbox and manual Oban testing so acceptance is not executed inline before commit; grant Sandbox access to spawned test/worker processes. A focused real queue test may run exclusively using a named test Oban instance and controlled release messages; neither sleeps nor a drain-only test proves concurrency one. No global executable/root swaps in async media tests. Read installed Oban/PhoenixTest APIs at implementation time before coding test helpers.

Focused cases only: successful MP3 and M4A, decorated generated inputs whose supported source tags/chapters/attached artwork survive in the final master before successful original cleanup (and after publication rerun), invalid upload/metadata with no acceptance, transaction insertion failure, ordinary timeout/failure through three attempts, successful/manual concurrent retry, after-publication DB failure/rerun without encode, invalid existing master refusal, cleanup failure ready+job-success with reference retained, already-absent cleanup and failed clear action, safe downloads, request protections and one browser flow. Existing preparation tests already cover corruption/truncation/normalization; extend them for rerun verification instead of duplicating an exhaustive permutation matrix.

At checkpoints run the targeted commands in todo.md, then `mix compile --warnings-as-errors`, `mix assets.build`, and `MIX_TEST_PARTITION=_upload_cEWbsB mix ci` before implementation completion. Real browser checks must exercise selection versus approval, closing/reopening during processing, live status, ordinary failure/retry, download/playback, keyboard controls, desktop/narrow layout, console and network failures. Generated media is sufficient for automated tests; an authorized representative local recording is still needed for the spec's real-upload evidence. Report that gap if none is supplied. No private signed URLs/library content in fixtures, logs or docs.

Document rare-hard-crash intervention: inspect book and Oban jobs, pause imports, confirm no worker/direct subprocess remains, use standard Oban cancellation/recovery only for the identified execution, then guarded `mark_failed`/`retry` on a stranded processing item as appropriate. Preserve approved identity/source; rerun verifies any published master. An invalid pre-existing master requires operator inspection, never automatic removal. Do not manually forge ready, delete unknown files or reset a database. A failed post-ready source-clear can be retried only after checked deletion/absence; the master stays downloadable.

## Official framework basis

Consulted versioned official docs during planning (not runtime proof):

- [Ash changeset lifecycle, private arguments and hooks, 3.37.2](https://hexdocs.pm/ash/3.37.2/Ash.Changeset.html): before/after transaction hooks are outside; `after_action` is inside the action transaction. [Atomic-compatible change hooks](https://hexdocs.pm/ash/3.37.2/Ash.Resource.Change.html) must support `atomic/3`; do not weaken lifecycle atomicity to attach enqueueing.
- [Oban insertion, 2.24.2](https://hexdocs.pm/oban/2.24.2/Oban.html), [workers](https://hexdocs.pm/oban/2.24.2/Oban.Worker.html), [unique jobs](https://hexdocs.pm/oban/2.24.2/unique_jobs.html): error returns retry/discard, standard backoff, explicit timeout, uniqueness conflict detection and limited uniqueness guarantees.
- [Telemetry](https://hexdocs.pm/oban/2.24.2/Oban.Telemetry.html): exception events follow recorded failure; terminal metadata state is `:discard` (not the job's string `discarded`). [Queues](https://hexdocs.pm/oban/2.24.2/defining_queues.html): limits are local. [Lifeline](https://hexdocs.pm/oban/2.24.2/Oban.Lifeline.html): time-based rescue may duplicate still-running work. Use 2.24 service configuration, not obsolete plugin snippets.
- [Oban migrations](https://hexdocs.pm/oban/2.24.2/Oban.Migration.html) and [manual testing](https://hexdocs.pm/oban/2.24.2/testing.html). Verify the singular `Oban.Migration.up/down` API in installed 2.24.2; the page includes older plural sample snippets.
- [LiveView uploads, 1.2.13](https://hexdocs.pm/phoenix_live_view/1.2.13/uploads.html), [Phoenix send_download, 1.8.15](https://hexdocs.pm/phoenix/1.8.15/Phoenix.Controller.html#send_download/3), [File.ln/2](https://hexdocs.pm/elixir/File.html#ln/2). The File page served 1.20.5; verify the pinned tool's documented behavior/local filesystem support during implementation.

## Assumptions and questions for supervisor

- Proposed defaults: one queue-consuming node, imports concurrency 1, three total automatic attempts per job, ordinary Oban backoff, 2-second detail polling, 20-hour worker deadline and 24-hour Lifeline rescue. Subprocess/probe budgets and 1 GiB upload cap stay as currently documented. Confirm single-node operation and hard-link-capable local filesystem; no new distributed lock/storage support is planned.
- Unknown whether any real persisted rows predate durable acceptance. Preserve them without auto-enqueue; inspect actual data before tightening constraints/adopting any row, especially a Storage marker whose ID differs from the current DB row. No reset or silent ownership rewrite.
- Confirm proposed series→album/source URL→comment mapping during P1, before M1 worker cleanup/UI exposure; preservation of supported existing tags/chapters/practical artwork is not deferred. Authorize a representative local upload for U14 listening evidence. If a concrete supported-content preservation requirement cannot be met, report that policy question before enabling successful original deletion; no retention alternative is silently approved.
- HLS remains FFmpeg-first feasibility with an operator STOP gate, not an approved custom-client fallback or promised reusable cover transport. M3 needs its own concrete safe-fetch design approval.
- An existing master that fails rerun verification, or a source removed outside the application, remains an actionable failure requiring manual attention. Automatic replacement or upload-source replacement is not an agreed product workflow.
