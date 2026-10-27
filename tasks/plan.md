# Implementation Plan: Local upload to verified audiobook master

Status: **Approved**

## Overview

Implement candidate #1: a supported local audiobook becomes a durable, verified, normalized master without depending on the importing request/browser. Extend the existing Phoenix/Ash/Postgres application; do not regenerate it. The implementation checklist is [todo.md](todo.md).

This is an **upload milestone**, not completion of `audiobook-backend` or the overall initiative. Development uses trusted local invocation of the same `SoundShelf.Library` acceptance action that the future LiveView will call. No upload HTTP API, browser form, temporary development endpoint, or separate import service is needed.

## Sources and current state

Read before planning:

- [Initiative](../SPEC.md), [backend specification](../SPEC-audiobook-backend.md), and [system design](../docs/system-design.md).
- [Backend instructions](../backend/AGENTS.md), [checks](../backend/README.md), `backend/mix.exs`, configuration, supervision tree, and router.
- `backend/lib/sound_shelf/library.ex`, `library/audiobook.ex`, and its atomic processing-state validation.
- Existing audiobook action/database/generator tests, sandbox support, migration, and resource snapshot.
- Planning skill, Definition of Done, Ash action/hook guidance, and security/interface-design skills.

Observed:

- `Audiobook` already has UUIDv7 identity, approved metadata, relative file references, unique paths, atomic lifecycle transitions, and stale-activity rejection.
- `accept_upload` currently accepts internal paths as ordinary arguments and only creates a record. `retry` only changes state. Neither queues work.
- `mark_ready` clears `upload_path` immediately. The approved spec instead requires retaining it until successful cleanup. The database already permits ready rows with or without that reference; a migration is not needed just for retention.
- Tests currently assert the old clearing behavior, exact action names, and path-based generator inputs. Update those assertions to the approved contract; preserve their security/regression coverage rather than deleting tests.
- Oban has now been added by the user: `backend/mix.exs` declares `~> 2.24` and `backend/mix.lock` resolves 2.24.2. Reuse that dependency/version; do not reinstall or upgrade it. Runtime supervision, queue configuration, and its database migration still remain. There is no storage/media implementation, worker, or master-download route. The router has only the home page and development tooling.
- FFmpeg and FFprobe 8.1.1 are available locally. Encoder availability, subprocess termination, malicious-input isolation, and media results still need proof. No baseline tests or migrations were run during planning.
- `tasks/plan.md` and `tasks/todo.md` were both absent. No existing work was overwritten. The user explicitly requested these files as this plan's task-list target; no Beadwork records are created during planning.

## Scope and proposed milestone boundary

### Included

- Server-owned staging/reservation for one `.mp3`/MP3 or `.m4a`/AAC upload; content and size validation.
- Explicit approved acceptance through shared Ash actions, with private staged-file references and no client-selected paths.
- Transactional audiobook/job acceptance, one end-to-end Oban job, serial import queue, three total automatic attempts, and guarded manual retry.
- Codec-preserving preparation at −16 LUFS, approved metadata precedence, supported metadata/chapter preservation, and preservation of existing embedded artwork where practical.
- Verification, readable collision-safe storage, atomic publication, verification/reuse after interrupted publication, best-effort cleanup, and retained staging references until cleanup succeeds.
- Backend-owned download-by-ID route. This is master access, not a web-library UI.
- Automated real-media/database/job tests, real local-file processing, secret-free evidence, and a hard-crash operator procedure.

### Deferred, explicitly incomplete

- HLS, all remote acquisition, and extension HTTP submission/protections.
- **Supplied remote-cover URLs**, including secure image fetching and replacement/warning persistence. Existing embedded artwork is included. This narrow milestone does not add a `cover_image_url` input and silently ignore it: it remains unsupported until its complete safe path exists. B5/B9 remain partially or wholly outstanding.
- Import forms, paginated library UI, live browser updates, and browser-upload lifetime verification. Library pagination/progress presentation are delivered with the subsequent web-library work, not claimed complete here.
- Accounts, deployment, deletion, metadata editing after acceptance, cleanup/reconciliation schedulers, idempotent creation, extra codecs, and new integrations.

**Review request:** approve this boundary, particularly deferring supplied remote artwork. This sequences the approved specification; it does not remove its later obligations or permit unsafe remote fetching.

## Architecture and contracts

### Responsibilities

- **Ash / `SoundShelf.Library`:** final input validation, acceptance, persisted lifecycle/activity, immutable approved metadata, retry eligibility, and transactional database side effects. Retain regular create/update/read actions where they fit. Do not add ordinary domain wrapper functions that duplicate actions, resource functions, or `authorize?: false`.
- **Storage:** technical reservation, durable copy, canonical containment/ownership checks, publication, and owned-file cleanup. No database state transitions or business validation wrappers.
- **Media:** bounded executable invocation, narrow content probing, preparation, and verification. No database writes. Use ordinary modules, not a process/service per responsibility.
- **Worker:** execute the single technical path, call Ash actions to persist results, and translate outcomes into Oban success/retry. No duplicated lifecycle rules. Job arguments contain only `audiobook_id`, never metadata, private paths, or media bytes.
- **Download controller:** call the domain and storage resolver, then send only a ready owned master. Never accept a path parameter or expose a storage root statically.

Names for new technical modules in the checklist are proposed, not a requirement to introduce a framework or one module per verb.

### Acceptance path

1. A trusted caller receives the server-side upload handle and reviewed metadata. Merely staging a file never creates an audiobook/job.
2. Allocate a server-generated UUIDv7, reserve a sanitized collision-safe author/book directory, and copy bounded bytes into application-owned durable staging. Keep ownership evidence tied to that identity. Probe only the approved staged local file.
3. Invoke the resource's create action with approved metadata and a **private** staged reference/identity. Do not expose `upload_path`, `storage_directory`, identity, state, or execution data as user-writable fields. A reference is an internal handoff, not an HTTP capability or cryptographic credential.
4. Persist the audiobook and insert its Oban job through an Ash action hook in the **same Repo transaction**. Insertion failure must roll both back. Long copying, probing, and FFmpeg work stay outside transactions.
5. On a definite acceptance failure, attempt cleanup only of the reservation/staging owned by this attempt. If commit outcome is uncertain, do not delete potentially accepted source files or replay creation; require checking the library/database. Exceptional leftovers are acceptable.

Use action hooks for transactional insertion. File staging is the trusted technical boundary before the create action, not filesystem work inside the resource or an ad hoc business-service layer.

### Processing/publication path

Reload by ID → inspect actual record/job state → resolve owned staged source → probe → prepare destination-filesystem candidate → verify → atomically publish without overwriting unrelated files → `mark_ready` retaining source reference → best-effort cleanup → private clear-source action after successful deletion/already-absent confirmation.

- Persist activities through the existing guarded actions. Do not create stage jobs or resumable checkpoints.
- A ready record on duplicate delivery must not be encoded again. A published candidate left before `mark_ready` must pass ownership and full relevant verification before reuse; file existence alone proves nothing.
- Reuse compares expected codec/container, metadata, source-relative duration, decodability, and normalization as appropriate. Retain the source through this window.
- Cleanup failure or source-reference-clear failure after readiness is logged and returns job success, not another encode attempt.
- Ordinary failures keep the record processing while Oban schedules another attempt; terminal exhaustion records a bounded safe audio error and marks failed. Manual retry atomically transitions failed → processing and inserts a job. Concurrent/stale retries lose cleanly; an insertion conflict must not commit a jobless processing transition.
- Queue/running/retry-wait truth comes from Oban, not `activity`. Tests inspect actual execution state. A future UI must treat processing without an active/scheduled job as needing attention, including when Oban history has been pruned.

### Local input isolation is an early stop gate

Protect the collection, private services, application files, and process capacity from malicious bytes, filenames, references, metadata, and derived paths.

- Use executable/argument arrays, no shell interpolation, no inherited standard-input interaction, finite time/output bounds, and confirmed termination of owned subprocesses on timeout/caller exit/shutdown.
- Force the validated MP3 or MOV/M4A demuxer; disable external data references and network protocols. A `file` protocol allowlist alone does **not** establish that arbitrary local reads are impossible. Prove the exact options available in the installed build using hostile playlist/concat/disguised-container/external-reference fixtures.
- Resolve roots and check every path component/ownership before copy, publish, read, or delete; reject symlinks and paths outside the owned book. Restrict application storage permissions. Test realistic replacement/race cases; do not claim protection from a hostile administrator who can rewrite the application's private storage.
- If the installed executables/built-in facilities cannot enforce local-read isolation or bounded child termination, stop and request approval for a specific containment/dependency change. Do not silently introduce an external service or weaken the contract.
- Bound/redact diagnostics before persistence **and** logging. Do not put absolute private paths, raw probe dumps, or source URL query tokens into Oban error history.

## Proposed defaults for review

These are implementation proposals, not changes to the approved media policy. Document actual settings and observed results before completion.

- Storage root: explicit local/runtime configuration, outside `priv/static`; staging below an application-owned root. Candidates live on the master's destination filesystem. Production must not silently fall back to a public directory.
- Upload cap: **1 GiB (1,073,741,824 bytes)**, per user review, enforced while copying as well as by a preliminary size check. Keep it configurable; test exact boundary behavior using small per-test limits rather than allocating gigabyte fixtures.
- Probe timeout: **30 seconds**; each analysis/encode/decode-verification subprocess: **6 hours**, configurable and finite. Serial processing is acceptable for this personal single-application deployment.
- Probe JSON cap: **1 MiB**; other captured subprocess diagnostics: **256 KiB**, drained without unbounded accumulation; stored error: at most **4096 characters**. Exceeding a required structured-output cap fails safely.
- Two-pass loudness measurement/preparation; one lossy output encode, not a lossy intermediate. Target **−16 LUFS**, proposed true-peak ceiling **−1.5 dBTP**. Use straightforward loudnorm settings, record linear/fallback behavior, and avoid accidentally adopting its high internal sample rate as the output rate.
- MP3: `libmp3lame`, quality 2. AAC/M4A: native AAC at 128 kbit/s. Preserve supported input sample rate/channel layout; no user-facing encoder/stereo/compression controls.
- Initial verification tolerances: loudness **±1 LU** on representative fixtures long enough for meaningful integrated measurement; duration difference at most **max(1 second, 0.1% of input duration)**, with codec-delay behavior documented. Reject zero/implausible duration and known corruption. Calibrate against fixtures and real inputs; explain any necessary adjustment rather than quietly relaxing assertions.
- Required tags: entered title → title, author → artist; optional series → an explicitly documented supported mapping (proposed album). Preserve other supported tags and chapters, with fixture-tested MP3/M4A mappings. Do not invent author/series entities or promise unsupported tag round-tripping.

## Dependency graph and task order

Dependencies are behavior prerequisites, not a proposal to build all schemas, then all services, then integrate at the end:

- **T1** bounded, isolated local probe → **T2** safe durable staged source → **T3** verified normalized MP3.
- **T3** → **T4** AAC/metadata/chapters/existing-artwork preservation.
- **T2** → **T5** approved staged source accepted through private domain boundary.
- **T5** → **T6** ready/cleanup lifecycle retaining the source.
- **T4 + T6** → **T7a → T7b** durable approved upload-to-master path.
- **T7b** → **T8** bounded serial execution/manual retry.
- **T8** → **T9** safe reuse across publication interruption → **T10** nonfatal cleanup.
- **T9 + T10** → **T11** ready-master download.
- **T8 + T11** → **T12** real-file evidence, recovery runbook, final gates.

T1–T6 each exercise a complete technical/domain input-to-result path with real fixtures/actions, rather than adding unused layers. T7 is the first complete asynchronous product path. Its small Oban runtime/schema prerequisite (T7a), using the dependency already added by the user, is explicitly separated from integration (T7b) to avoid an oversized change; it is not advertised as a standalone usable feature. No stub worker or fake-ready shortcut is an intermediate deliverable.

### Phase 1 — Safe local source to verified MP3

- T1: Prove bounded local-media probing and isolation.
- T2: Stage an owned supported upload without starting an import.
- T3: Prepare and verify a normalized MP3 candidate.
- **Checkpoint A:** real staged-source → verified-candidate path works; isolation/termination proof passes before queue work.

### Phase 2 — Supported masters and acceptance invariants

- T4: Produce AAC/M4A masters with supported metadata, chapters, and existing artwork preservation for both formats.
- T5: Accept only reviewed metadata plus a trusted private staged reference.
- T6: Keep durable sources through readiness until confirmed cleanup.
- **Checkpoint B:** synchronous technical and real Ash paths pass; no premature source loss or privileged public inputs.

### Phase 3 — Durable execution

- T7a: Wire supervision, queue/test configuration, and the migration for the existing Oban dependency.
- T7b: Make a committed approved upload complete through one real job.
- T8: Prove bounded automatic attempts, serial execution, and transactional manual retry.
- **Checkpoint C:** first asynchronous upload works after accepting caller termination; two imports serialize; failures/retries remain truthful.

### Phase 4 — Recovery and master access

- T9: Recover a verified published master without re-encoding.
- T10: Complete successfully despite owned-file cleanup failures.
- T11: Download only a ready, readable, owned master by ID.
- **Checkpoint D:** publication/cleanup fault injection and HTTP file tests pass; no exposed candidates or duplicate encoding.

### Phase 5 — Evidence and handoff

- T12: Run real local-file processing, record evidence, and document hard-crash intervention.
- **Checkpoint E:** full quality gates, security/scope review, and human acceptance; record deferred acceptance cases honestly.

Each executable increment has at most roughly five listed primary files; tests/fixtures and the generated Oban migration are included. The existing Oban dependency/lock entries are inspected, not scheduled for replacement. If implementation expands beyond that boundary, split/review it before coding rather than hiding a large change behind one checklist item.

## Acceptance coverage and verification

- **B1:** T2/T5/T7b — upload validation, approval, private inputs, durable staging, commit/rollback, owned cleanup.
- **B2:** T7b/T8 — caller independence, actual serial processor execution, real queued/executing/retryable state. Mocked/drained jobs alone do not prove concurrency.
- **B3:** T1/T2/T4 — MP3/M4A content/container validation and retained sources. HLS cases deferred.
- **B4:** T3/T4/T9/T12 — real encoding, loudness, metadata/chapters/artwork mappings, corruption/truncation checks, publication reuse.
- **B5:** T4 covers existing artwork only. Supplied remote artwork, replacement, and warning storage remain deferred.
- **B6:** T2/T9/T11 — traversal/symlinks/ownership/collisions, stable retry paths, ready-master-only download.
- **B7:** T6/T8/T9/T10/T12 — exhaustion, retry races, reuse, cleanup semantics, guarded operator procedure.
- **B8:** T5 covers domain privileged-input rejection; T11 keeps existing browser pipeline protections. Extension mutation/header/origin/CORS cases remain deferred with that endpoint.
- **B9:** no remote connections are introduced. The positive remote-fetch policy suite remains deferred; local uploads must not escape through FFmpeg.
- **B10:** T1/T2/T3/T8/T10 — limits, malformed probe output, abnormal exits, child termination, diagnostic redaction, malicious local references.

Use ExUnit, Postgres, existing DataCase/ConnCase and generator conventions, isolated temporary roots, generated/redistributable short fixtures, and Oban helpers. New media tests execute FFmpeg/FFprobe, with no skipped-media mode used to claim success.

**All tests in this milestone must use `async: true`; no serialized-test exceptions.** Design isolation rather than disabling concurrency:

- Every test that uses the filesystem must opt into ExUnit's built-in `:tmp_dir` tag (`@tag`, `@describetag`, or `@moduletag`) and receive `%{tmp_dir: tmp_dir}` from its test context. Create writable fixtures, storage/staging/candidate roots, fake executables, and sentinel files beneath that directory; fixture helpers must accept the supplied root rather than inventing temporary paths. For containment tests, place the simulated outside-storage target in a sibling directory still beneath `tmp_dir`. Do not use custom temporary-directory allocators, shared writable fixture directories, or `System.tmp_dir!()` as an alternative.
- Pass storage roots derived from `tmp_dir`, limits, executable dependencies, and fault injection explicitly through per-test options/context. Do not mutate application environment, process-wide working directory, or other global configuration during tests, even with restoration afterward.
- Give each test its own supervised Oban instance/processor identity, queue data, temporary root, and scoped event capture. The test instance must not consume another test's jobs. Keep suite-wide test defaults fixed; use version-supported per-instance controls rather than toggling the application's shared processor/testing mode. Keep persisted job args limited to `audiobook_id`.
- Use sandbox owners in unshared mode and explicit allowances for every cooperating worker/task; extend existing test support instead of introducing a parallel hierarchy. Caller-lifetime tests terminate the accepting caller, not the test's sandbox owner.
- Real retry races requiring independently committed connections cannot be proved with tasks multiplexed over one sandbox connection. Give those tests a uniquely owned database or schema with independently owned connections and isolated Repo/Oban routing, scoped migrations, and teardown. They must still run asynchronously alongside other tests; no unscoped truncation, shared-mode sandbox, global lock, or access to operator development data.
- Use messages/monitors and bounded barriers for race/serialization evidence. Run the relevant suites together with multiple seeds to expose cross-test leakage; a queue concurrency-one assertion concerns that test's processor, not ExUnit scheduling.

If the initial harness cannot provide this isolation, redesign it before proceeding; do not fall back to `async: false` or weaken real-execution/race assertions.

Every task follows red → green → refactor for new behavior. Focused commands are in [todo.md](todo.md); all run from `backend/`. Checkpoints run `mix compile --warnings-as-errors`, `mix assets.build`, and `mix ci`. Do not weaken gates, remove assertions to get green, or introduce numerical coverage claims. Verify baseline before implementation and report environmental blockers separately from regressions.

T12 records a real permitted local audiobook flowing through the managed application, termination of its accepting caller while processing continues, direct playback/inspection, and download of the same ready master. No browser-upload claims are made without the later web UI. No private media or filesystem/session data is committed as fixtures.

## Risks and mitigations

- **Local media can trigger nested reads/fetches or hang:** retire this risk at T1, not after building the worker; stop if containment cannot meet the contract.
- **Database and disk cannot commit together:** owned staging before job visibility; verify/reuse after rename; preserve source until ready cleanup; no automatic reconciliation subsystem.
- **Job insertion hooks can accidentally lose atomicity:** use the same Repo transaction and force insertion failures in acceptance/retry tests. Read version-specific Ash/Oban docs before implementing hooks; do not infer correctness from a happy path.
- **Manual retry races or queue tests can pass only under mocks or leak across tests:** use async tests with per-test Oban identities/job isolation, explicit sandbox allowances, and independently owned connections for genuine database races. Fixed test defaults and injected per-test context replace global mutations or serialized tests. Queue concurrency one assumes this single managed application, not a new multi-node deployment guarantee.
- **Media preservation differs by container:** generated chapter/tag/artwork fixtures, full decoding, measured normalization, real-import evidence, and explicit documented unsupported mappings.
- **Storage collisions and symlink replacement:** exclusive reservation, server-assigned ownership, restricted roots, checked/no-overwrite publication, and adversarial filesystem tests.
- **Post-ready failures cause duplicate work:** cleanup returns success and reference-clear failure cannot fail the audio job; ready replay is a no-encode success path.
- **Scope creep into all backend work:** leave HLS/remote artwork/client APIs/UI visibly incomplete. Do not add cover columns, registries, schedulers, execution-history resources, or unnecessary dependencies in anticipation.

## Review decisions and open questions

There are no blocking product-requirement questions before reviewing this plan. Please approve:

1. The local-upload milestone boundary, including deferring supplied remote-cover support and browser-upload verification.
2. The remaining proposed configurable limits, encoder defaults, and fixture verification targets (subject to documented technical validation). The 1 GiB upload cap, async-only tests, and use of ExUnit's `:tmp_dir` for filesystem tests are settled by user feedback.
3. The backend download route as part of this milestone, without adding the library UI.

Technical discovery is explicitly gated: feasibility of local-read/process isolation, version-specific Oban/Ash hooks, and format preservation must be verified during implementation. Any new dependency/containment/policy requirement comes back for approval. Oban is already declared and locked; its required migration/runtime wiring remain authorized by the spec. No dependency replacement, unrelated upgrade, new application schema, or CI change is proposed.

Work is sequential by default. Later independent media/storage/download tests could be split across authorized workers, but this plan does not authorize delegation. Shared action/migration/worker changes must stay coordinated.

## Planning verification

- [x] Specs, relevant code/tests, existing conventions, and quality gates inspected read-only.
- [x] Existing plan/task paths checked; no incomplete plan overwritten.
- [x] Dependency graph, vertical behavior slices, bounded implementation increments, risks, and phase checkpoints recorded.
- [x] Every task has acceptance criteria, verification, dependencies, and likely files in `tasks/todo.md`.
- [x] Only the two requested planning documents are written.
- [ ] Human reviewed and approved the plan before implementation.
