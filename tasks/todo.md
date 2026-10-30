# Tasks: completed-HLS acquisition — revised

Read [plan.md](plan.md). The operator's implementation request authorized Task 1's bounded investigation, and that spike has now been executed on `spike/hls-ffmpeg-feasibility` (stacked on `plan/completed-hls-acquisition`). **Task 1 is complete and ended in a decisive failure**: native FFmpeg works functionally (MP3/AAC stream copy) but enforces no public-destination/peer policy and does not propagate TLS trust settings to nested HLS requests. Findings: [hls-feasibility.md](hls-feasibility.md). The mandatory operator decision is **outstanding**; Tasks 2–3 remain blocked and no client/parser/dependency architecture is selected. A fresh Codex review agent reviews Task 1, with required findings fixed before any next task. The final branch removing `tasks/plan.md` and `tasks/todo.md` is deferred until all approved work is complete.

## Task 1 — Timeboxed FFmpeg-first feasibility spike

**Description:** In one focused session (maximum two hours, stop earlier on a decisive failure), determine whether the installed/pinned FFmpeg can acquire completed HLS with stream copying while enforcing the actual required safeguards. Use short generated recordings and controlled test-owned endpoints/sentinels. Do not implement production acquisition or install/upgrade dependencies. Unknown results remain unknown, not passes.

**Acceptance criteria:**
- [x] Record executable/version/build/TLS backend, exact options and minimal reproductions. Generated ended MP3/AAC and variant fixtures establish packet-copy/container behavior and deterministic selection; live and VOD-without-ENDLIST cases establish rejection or a concrete gap. Identify the smallest reliable check of ENDLIST on the selected media snapshot actually acquired, not merely a successful exit. Check representative-source features/compatibility early only with later operator authorization; otherwise mark compatibility unknown before choosing a subset. — Done: FFmpeg 8.1.1 (Homebrew ffmpeg-full), GnuTLS TLS backend, options captured in `scratch/hls-feasibility/evidence/`; MP3/AAC stream copy observed; selection deterministic but equals the first-listed variant while both variants are probed; live and VOD-without-ENDLIST are **not** rejected (reload loop + partial output); no native ENDLIST check exists (smallest reliable check = a bounded fetch of the selected media playlist, a missing helper left unbuilt); representative-source compatibility recorded as **unknown**.
- [x] Report pass/fail/unknown for the three focused groups in `plan.md`: explicit chain AND hostname verification with nested propagation; actual public-HTTPS destination enforcement (IPv4/IPv6, literals/mapped, mixed DNS/rebinding, credentials/local protocols and redirects); and enforceable nested-request/redirect/byte/network/overall limits plus bounded/redacted subprocess diagnostics. Include valid and hostile controlled secondary requests, including variants, segments, maps and keys. Do not build a cross-product, contact private services, use source sessions or present loopback capability tests as passing production public-destination policy. — Done in `hls-feasibility.md` §3: top-level chain+hostname PASS, nested propagation **FAIL**, public-destination enforcement **FAIL** (real connections to loopback v4/v6 and an RFC1918 peer), limits partially native (redirects) with bytes/deadlines **FAIL**, diagnostics leak the query token and need redaction. Loopback/private results are reported as failures of policy, never as a passing public-destination result.
- [x] Produce a short feasibility report separating actual observations, official docs/source claims and missing/unknown controls. Include request/connection evidence and the smallest failing safeguard/reproduction, if any. Proposed budget values are evaluation targets, not promised FFmpeg controls; harness deadlines cannot stand in for download-byte or connection restrictions. No architecture/dependency/client implementation follows automatically. — Done: `tasks/hls-feasibility.md` §1–§6.

**Verification / future commands (not executed now):**
- [x] Capture `ffmpeg -version`, `ffmpeg -buildconf`, `ffprobe -version`, `ffmpeg -protocols`, `ffmpeg -h protocol=tls`, `ffmpeg -h protocol=https`, `ffmpeg -h demuxer=hls`; note unsupported help/options rather than assuming them available. Inspect source matching the actual backend/version when documentation disagrees. — Done: `scratch/hls-feasibility/evidence/ffmpeg-version.txt` and `ffmpeg-help.txt`; source read for n8.1.1 (`aviobuf.c`, `hls.c`, `http.c`) matching the installed version.
- [ ] Run a bounded Runner-based harness, e.g. `MIX_ENV=test MIX_TEST_PARTITION=_hls mix run ../scratch/hls-feasibility/run.exs` once authored. Give each generated experiment the proposed 20-second deadline/256 KiB capture bound; inspect test-owned endpoint/sentinel observations and real restricted output probes. If executables/dependencies or safe public/DNS fixtures are unavailable, record the gap instead of installing or modifying system networking without approval. — **Not run as written.** Backend dependencies are not installed and installing them was ruled out by the operator, so the production `SoundShelf.Media.Runner` could not be used; the spike used a stdlib-only bounded harness (`scratch/hls-feasibility/run.exs`, 20 s deadline, 256 KiB output cap) with test-owned TLS/HTTP servers. This is **not** production-Runner evidence, and no public/DNS fixture was available (recorded as a gap, not installed around).
- [x] Review the report against the necessary controls, not just working audio. A real native connection counterexample can establish failure; mocks, DNS prechecks and accepted flags alone cannot establish success. Leave production/spec/system-design changes absent. — Done: real native connections to loopback/private peers are the decisive failure; no production, spec or `docs/system-design.md` change was made.

**Dependencies:** operator approval to run the spike; available pinned tools/dependencies and controlled fixtures. Representative private/signed-source access requires separate later authorization. No new dependency approval is assumed.

**Likely future files:** `scratch/hls-feasibility/run.exs` and small generated fixture/endpoint support under that ignored directory; `tasks/hls-feasibility.md` for secret-free results. Reuse existing `MediaFixtures`/Runner where practical. No production module or permanent fetch infrastructure.

**Scope:** one bounded research session, approximately 2–3 authored files. Not an exhaustive security certification; unproved mandatory controls block continuation.

## Mandatory checkpoint — STOP for operator decision

- [x] Present the exact binary/backend/options, functional and practical-compatibility findings, necessary-control pass/fail/unknown results and minimal reproductions. Never save private URLs/query tokens/content or unredacted logs in the report. — Done in `tasks/hls-feasibility.md` and the Task 1 report to the operator; the evidence transcript is redacted.
- [ ] **STOP.** If native FFmpeg meets the contract, obtain approval for the small FFmpeg producer, observed supported subset and enforceable finite budgets before refining Task 2. If it fails, present the specific missing safeguard and smallest compliant alternatives for decision before custom-client design. Unknown mandatory controls are not a go. — **STOP performed at the end of Task 1**: native FFmpeg fails the mandatory safeguards; the specific missing safeguards and the smallest compliant alternatives are listed in `tasks/hls-feasibility.md` §5. The **operator decision is still outstanding**, so this box stays open.
- [x] Do not automatically promote Mint, build a bespoke parser/downloader, add a proxy/service/sandbox, waive policy or run unrestricted FFmpeg after a precheck. Any alternative requires its own approved design; Tasks 2–3 do not authorize it. — Observed: nothing was implemented, no dependency added, no proxy/sandbox, no policy waiver, no precheck-plus-unrestricted-FFmpeg design.

## Task 2 — Conditional: approved standalone producer

**Description:** Only after the checkpoint, refine and implement the smallest approved FFmpeg-based acquisition using demonstrated controls. If another approach is chosen, replace this placeholder with an approved plan rather than improvising it.

**Acceptance criteria (conditional):**
- [ ] Native fetching, deterministic selected-ended-playlist checking, supported inputs and finite limits match the reviewed evidence. Live, inaccessible, malformed and unsupported inputs fail clearly without accepted partial audio, skipped missing media or blanket conversion to AAC. Generated MP3 and AAC acquire by stream copy into MP3/compatible M4A with no lossy intermediate; supported metadata/chapters/artwork preservation is retained and limitations documented, not silently waived.
- [ ] Reuse reserve → allocate source attempt → fixed complete source → finish → neutral reference. The DB-free producer creates no record/job/publication and accepts no client paths. One existing `Media.prepare_source/3` handoff smoke test per format proves reuse; preparation still owns normalization/verification and retains the source.
- [ ] Focused regression tests retain actual-connection TLS/public-destination controls, local-media isolation and Runner bounds. Required controls must be enforced, not merely exposed as configuration. No new framework, registry or segment-resume/catalogue.

**Verification (after refinement):** `MIX_TEST_PARTITION=_hls mix test test/sound_shelf/hls_test.exs test/sound_shelf/storage_test.exs test/sound_shelf/media`; `mix compile --warnings-as-errors`. Include the reviewed controlled HTTPS/real-media reproductions, not only mocks.

**Dependencies:** Task 1 **and explicit operator go decision**; evidence-derived subset/budgets. No unconditional new dependencies.

**Likely files:** tentative `backend/lib/sound_shelf/hls.ex`, `backend/test/sound_shelf/hls_test.exs`, `backend/test/support/media_fixtures.ex`; refine after the gate. Reuse Storage/Probe/Runner rather than rebuilding the shared boundary.

**Scope:** provisional Medium, roughly three files; not ready for implementation before the gate.

## Task 3 — Conditional: cleanup, standalone evidence and handoff

**Description:** After the approved producer works, finish ordinary failure tests and documentation. No schema/action/endpoint/worker integration belongs here.

**Acceptance criteria (conditional):**
- [ ] Failed acquisition cleans its partial source/necessary scratch through checked owned Storage operations, preserves the primary failure on cleanup refusal and never deletes another attempt/reservation/candidate. Completed sources remain for preparation; preparation cleans failed candidates. HLS retries reacquire rather than resume. Logs/results are bounded safe reasons, not URLs/secrets/raw command output/private paths. Add only scratch helpers demonstrated necessary by the approved approach.
- [ ] Document exact versions/options, observed supported inputs, enforceable settings, generated/public HTTPS evidence and later authorized representative playback/inspection. Distinguish gaps from passes. Metadata/chapters, normalization, publication and whole-import/browser/download evidence remain required in shared/later integration; standalone source success is not a finished master or proof of original-book completeness.
- [ ] Preserve the durable track's integration contract: minimal later HLS persistence, then transactional acceptance plus branching of one end-to-end worker only after durable uploads and standalone acquisition. Job args contain only `audiobook_id`; reruns verify/reuse an owned published master before acquiring/encoding; worker coordinates Storage's success cleanup; post-ready cleanup failure is warning/job success, never another encode.

**Verification (future, from `backend/`):**
- [ ] `MIX_TEST_PARTITION=_hls mix test test/sound_shelf/hls_test.exs test/sound_shelf/storage_test.exs test/sound_shelf/media`
- [ ] `mix compile --warnings-as-errors`; `mix assets.build`; `MIX_TEST_PARTITION=_hls mix ci`
- [ ] Record the authorized controlled-public-HTTPS standalone run and representative evidence/gaps. Repository test aliases run `ash.setup` against the isolated test partition; do not use database reset/setup/seed commands. No checks were run in this revision.

**Dependencies:** approved/refined Task 2; authorized evidence inputs. Unavailable evidence must remain explicit.

**Likely files:** producer/focused test as needed, `backend/docs/local-media.md`, `backend/README.md`; a checked Storage helper only if justified at the gate (split work if it exceeds five files). No specs or `docs/system-design.md` changes.

**Scope:** provisional Small/Medium; refine after Task 1, not a second architecture roadmap.

### Conditional completion checkpoint

- [ ] Relevant tests/backend checks and documented network/media evidence support the approved implementation; verification gaps and remaining integration work are visible.
- [ ] Supervisor/operator review confirms hobby-sized scope and unchanged safeguards. This revision itself completes planning only, not the spike or implementation.
