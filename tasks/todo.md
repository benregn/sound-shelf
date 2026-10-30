# Tasks: standalone completed-HLS acquisition

Operator decision: use a standalone application fetcher, initially for the supplied PubHub
media-playlist shape. Read [plan.md](plan.md) and `SPEC-audiobook-backend.md`. Each task gets a
stacked branch, fresh MiniMax implementation agent, fresh Codex reviewer, fixes before advancing,
and frequent commits/pushes. Keep hobby-sized solutions; reject unsupported HLS features rather
than implementing a universal client/parser.

## Task 1 — FFmpeg-first feasibility (complete)

- [x] Reviewed bounded no-go recorded in [hls-feasibility.md](hls-feasibility.md).
- [x] Operator chose application fetching; native FFmpeg downloading is rejected.
- [x] Inspected authorized representative manifest: direct ended version-3 media playlist,
      five MPEG-TS references, identity AES-128, one key URI, explicit IV, signed HTTPS URLs.
      Codec/full acquisition remain unverified. No key or segment was fetched for this inspection.
- [x] Removed spike scratch/generated files and throwaway reproduction script. Historical
      committed reproduction remains recoverable from `a2339e9`; no experimental code is reused.
- [x] Spec/plan/tasks direction update approved by Codex, committed and pushed **before implementation**.
      Branch: `hls-fetcher-scope`, on `spike/hls-ffmpeg-feasibility` (the remote already has a `docs` branch, so a `docs/...` branch name cannot be pushed).

## Task 2 — Bounded public-HTTPS transport

**Status:** implementation done on `hls/bounded-https` (stacked on the reviewed/pushed
`hls-fetcher-scope` documentation branch); **awaiting independent Codex review**, not
globally done. Fresh MiniMax implementation and Codex review sessions; no later task
starts before required review fixes.
**Scope:** a small synchronous transport using existing locked libraries, not a client framework.

**Acceptance:**
- [x] Verify versioned library docs/source; implement actual address-pinned public-HTTPS
      connections with chain/hostname checks, public IPv4/IPv6/mapped policy and rejection of
      mixed DNS answers, URL credentials and unsafe schemes. No pooled re-resolution bypass.
- [x] Redirect targets are revalidated; shared finite request/byte/idle/absolute/overall budgets
      in the plan are enforced during work. Results/errors/logs expose no URLs, tokens or paths.
      No unbounded response buffering, implicit retries or cookie/proxy forwarding.
- [x] Focused real-connection TLS and adversarial destination/redirect/limit tests pass;
      distinguish policy tests from loopback capability tests and document unavailable evidence.

**Implementation (2026-10-30, fresh MiniMax agent):**
- `backend/lib/sound_shelf/hls/http.ex`: `SoundShelf.HLS.HTTP` (synchronous transport) plus its
  `SoundShelf.HLS.HTTP.Budget` struct. One connection per request; URL policy; DNS answers
  resolved once and checked (all public, no mixed set); connection pinned to the approved
  address while TLS keeps the original hostname for SNI, chain and hostname verification; the
  actual peer address is compared with the pinned address; redirects explicit, revalidated and
  charged to the shared budget (requests, received bytes, 15 s idle, 60 s request, 4 h overall).
  Mint 1.11 (already locked) is now a direct dependency; no new package and no version change.
- `backend/lib/sound_shelf/hls/http/destination.ex`: URL and address policy (public IPv4/IPv6,
  IPv4-mapped and other embedding forms refused; IP-literal hosts refused because TLS needs a
  name).
- `backend/test/support/tls_fixture.ex`: runtime-generated CA and leaf certificates and a
  loopback TLS server. Nothing secret is committed.
- `backend/test/sound_shelf/hls/http_test.exs`: 34 focused tests (policy, destination, redirect,
  limits, TLS capability). The loopback capability tests use the explicit fixture override
  (`allowed_addresses`/generated CA) and do not claim a public policy pass.
- Checks: `MIX_TEST_PARTITION=_hls mix ci` green (251 tests, credo --strict clean, no clones,
  reach OK). Focused public HTTPS check against the authorized manifest URL succeeded
  (status 200, 1,663 bytes, one request); the manifest body and its signed references were
  neither logged nor stored.
- Known gap for the reviewer: URL ports are taken from the URL (no 443-only restriction); the
  IPv6 peer comparison and a controlled mixed-DNS answer set are only covered by the injected
  resolver, not by a controlled public DNS server.

**Verify:** focused new transport tests with `MIX_TEST_PARTITION=_hls`; compile with warnings
as errors; independent review and fix required findings before Task 3.
**Likely files:** `backend/lib/sound_shelf/hls/http.ex`, focused HTTP tests, a small TLS fixture
helper, `backend/mix.exs` only if declaring an already-locked library directly. No new versions.
**Dependencies:** reviewed documentation commit. Restore locked dependencies only; no DB reset,
setup or seeds. **Size:** Medium (about 3–5 files).

## Task 3 — Narrow completed-media manifest

**Status:** pending Task 2 review.
**Acceptance:**
- [ ] Pure bounded parser accepts valid nonempty ended media snapshots with finite positive
      EXTINF durations and ordered references; relative references resolve against the effective
      fetched URL. It never downloads or refetches a different snapshot.
- [ ] Supports ordinary unencrypted MPEG-TS and the observed one identity AES-128 key with
      explicit IV. Clearly rejects live, malformed, master/alternate, key rotation, implicit IV,
      map, byte-range, discontinuity and other unsupported acquisition-affecting features.
- [ ] Generated fixtures cover supported shape, encryption declarations and ordinary rejection;
      no signed source URL, key or private content committed. Deterministic variant selection
      remains out of scope because masters are rejected.

**Verify:** focused parser tests; compile warnings-as-errors; independent review/fixes.
**Likely files:** `backend/lib/sound_shelf/hls/manifest.ex`, focused manifest tests.
**Dependencies:** Task 2. **Size:** Small (about 2 files).

## Task 4 — Owned standalone producer and preparation handoff

**Status:** pending Task 3 review.
**Acceptance:**
- [ ] Sequentially fetch/decrypt supported segments through Task 2, enforce shared budgets and
      assemble bounded local input; use restricted local FFmpeg stream copy into MP3 or AAC/M4A.
      Validate expected duration/complete decode; no lossy intermediate or accepted partial audio.
      Unsupported codec/payload/encryption fails clearly. No remote reference reaches FFmpeg.
- [ ] Reuse reserve -> allocate -> finish -> neutral reference. Only minimal checked owned scratch
      support if necessary; clean partial scratch/source on failure, preserve primary error,
      reservation and sibling attempts, retain complete sources. No records/jobs/publication.
- [ ] Real generated MP3/AAC (including AES-128) acquire successfully, one existing preparation
      handoff smoke test per format passes, failure/cleanup/limit/isolation tests pass. Inspect
      metadata/chapters/artwork support or report a concrete blocker rather than silently waive it.

**Verify:** new producer + storage + media tests under `MIX_TEST_PARTITION=_hls`; compile
warnings-as-errors; independent review/fixes.
**Likely files:** `backend/lib/sound_shelf/hls.ex`, focused HLS tests, existing media fixtures,
`storage.ex`/storage tests only for a necessary checked scratch helper. Split further if >5 files.
**Dependencies:** Tasks 2–3. **Size:** Medium.

## Task 5 — Standalone source evidence and documentation

**Status:** pending Task 4 review.
**Acceptance:**
- [ ] Focused authorized-source acquisition/inspection records only safe feature, codec,
      duration/format and compatibility results. Never retain signed URLs, keys or raw source
      content in git. Failure/access gaps remain explicit; no authentication/DRM bypass.
- [ ] Document supported subset, finite settings, source API, cleanup/retry behavior and remaining
      later integration. Standalone success is not publication, normalization or book completeness.
- [ ] Focused tests, `mix compile --warnings-as-errors`, `mix assets.build` and isolated
      `MIX_TEST_PARTITION=_hls mix ci` pass, or report an explicit blocker without weakening gates.
      Repository test aliases run `ash.setup`; do not run setup/reset/seed commands separately.

**Verify:** above checks plus independent review/fixes; safe standalone evidence summary.
**Likely files:** `backend/docs/local-media.md`, `backend/README.md`, evidence note if necessary.
**Dependencies:** Task 4. **Size:** Small.

## Task 6 — Final stacked cleanup

**Status:** pending all prior task reviews and checks.
- [ ] Create final stacked branch removing only `tasks/plan.md` and `tasks/todo.md` after all
      implementation/checks are complete. Preserve durable findings in spec/docs/evidence note.
- [ ] Review cleanup, commit/push and update stacked PRs. Confirm clean worktree and clear
      verification/integration gaps in final handoff; no automatic merging.

**Verify:** `git diff --check`, no broken links to removed task files, stack/remote inspection.
**Dependencies:** all earlier tasks. **Size:** Small (two deletions plus necessary link cleanup).
