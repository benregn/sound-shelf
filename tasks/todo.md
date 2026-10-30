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

**Status:** complete and **Codex-approved** on `hls/bounded-https` (stacked on
`hls-fetcher-scope`). All eight original and two follow-up required findings were fixed
before advancing. The reviewer independently reran 50 focused tests with no warnings;
implementation-agent full CI passed 267 tests. Evidence gaps below remain explicit.
**Scope:** a small synchronous transport using existing locked libraries, not a client framework.

**Acceptance:**
- [x] Verify versioned library docs/source; implement actual address-pinned public-HTTPS
      connections with chain/hostname checks, public IPv4/IPv6/mapped policy and rejection of
      mixed DNS answers, URL credentials and unsafe schemes. No pooled re-resolution bypass.
- [x] Redirect targets are revalidated; shared finite request/byte/idle/absolute/overall budgets
      in the plan are enforced during work. Outward errors/logs expose no URLs, tokens or paths;
      internal responses contain secret-bearing body/headers/effective URL and are never diagnostics.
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

**Review fixes (independent Codex review, all 8 required findings):**
1. IPv6 policy now requires the global unicast space (`2000::/3`) and excludes the
   special-use ranges inside it (IETF protocol assignments `2001::/23`, documentation
   `2001:db8::/32`, 6to4 `2002::/16`, AS112 `2620:4f:8000::/48`, documentation `3fff::/20`);
   site-local, benchmark, reserved and documentation addresses are refused with boundary tests.
2. Name resolution looks up both families independently: a family without records is skipped,
   a family whose lookup failed makes the resolution incomplete and is refused
   (`Destination.combine/2`).
3. Name resolution, connection establishment and reading run inside the request and overall
   deadlines: the resolver runs in a worker that is killed when the deadline passes, the
   connect timeout is the smaller of the two remaining budgets and no work starts after a
   deadline has passed. During-work deadline tests were added, not only pre-expired ones.
4. Header values are no longer lowercased, so a redirect target keeps its case; a mixed-case
   signed redirect is a regression test.
5. The address family of the pinned address selects the transport family explicitly
   (`inet6`/`inet4`), both families are resolved independently and a generated IPv6 loopback
   TLS fixture proves an IPv6 connection.
6. Response headers and trailers are kept apart, so a trailer can no longer replace the
   initial headers; a wire-level chunked response with `Content-Encoding: gzip` and a
   trailer is refused.
7. A successful response carries the effective (final, validated) URL next to the body and
   the headers; the module documents that body, headers and effective URL are internal,
   secret-bearing transport data while the error reasons stay safe.
8. The connection is closed on every path after it was opened, including a refused peer and
   an exception while the request runs.
- Review verification: the unused-variable warning in the focused test file is gone.
- Checks after the fixes: `MIX_TEST_PARTITION=_hls mix ci` green (262 tests, credo --strict
  clean, no clones, reach OK, warnings as errors). The authorized public manifest check still
  succeeds (status 200, 1,663 bytes, one request).
- Still unverified (kept explicit): a real public IPv6 destination, a controlled public
  DNS/mixed-answer or rebinding server, an expired certificate, and a reproduced
  peer-mismatch rejection.

**Second review fixes (two remaining required findings):**
9. A status event now starts a new response: the headers of an earlier informational
   response (1xx) are dropped, so a `103 Early Hints` can no longer hide the
   `Content-Encoding` of the final response, while the final headers stay protected from
   trailers. Wire-level regression tests cover the reviewer's `103 Link` + `200
   Content-Encoding: gzip` response and a `103` + `302 Location` response.
10. A timed out name resolution is cancelled safely: the worker is killed, its exit signal is
    awaited with a bounded confirmation and a result that raced the cancellation is dropped,
    so tested ordinary cancellations leave no reply in the caller's mailbox. The one-second
    cleanup fallback is bounded confirmation, not an unconditional guarantee under VM stalls.
    A resolver that raises is
    contained and reported as `:dns_resolution_failed`. Tests cover the timeout cleanup, a
    lookup that finishes just in time and a crashing resolver.
- Checks after the second fixes: focused suite 50 passed, `MIX_TEST_PARTITION=_hls mix ci`
  green (267 tests, credo --strict clean, no clones, reach OK, warnings as errors) and the
  authorized public manifest check still succeeds (status 200, 1,663 bytes, one request).

**Verify:** focused new transport tests with `MIX_TEST_PARTITION=_hls`; compile with warnings
as errors; independent review and fix required findings before Task 3.
**Likely files:** `backend/lib/sound_shelf/hls/http.ex`, focused HTTP tests, a small TLS fixture
helper, `backend/mix.exs` only if declaring an already-locked library directly. No new versions.
**Dependencies:** reviewed documentation commit. Restore locked dependencies only; no DB reset,
setup or seeds. **Size:** Medium (about 3–5 files).

## Task 3 — Narrow completed-media manifest

**Status:** complete and **Codex-approved** on `hls/media-manifest`. All four production
findings and the follow-up regression-test correction were fixed before advancing. The reviewer
independently reran 106 focused tests and confirmed that removing the ENDLIST guard makes a
regression test fail. Full backend CI passed 323 tests. Production acquisition remains Task 4.
**Acceptance:**
- [x] Pure bounded parser accepts valid nonempty ended media snapshots with finite positive
      EXTINF durations and ordered references; relative references resolve against the effective
      fetched URL. It never downloads or refetches a different snapshot.
- [x] Supports ordinary unencrypted MPEG-TS and the observed one identity AES-128 key with
      explicit IV. Clearly rejects live, malformed, master/alternate, key rotation, implicit IV,
      map, byte-range, discontinuity and other unsupported acquisition-affecting features.
- [x] Generated fixtures cover supported shape, encryption declarations and ordinary rejection;
      no signed source URL, key or private content committed. Deterministic variant selection
      remains out of scope because masters are rejected.

**Implementation (2026-10-30, fresh MiniMax agent):**
- `backend/lib/sound_shelf/hls/manifest.ex`: `SoundShelf.HLS.Manifest` with
  `parse/2` — a pure parser over exactly one fetched snapshot. It takes the playlist body and
  the transport's effective URL (`URI.t()`), and returns
  `{:ok, %SoundShelf.HLS.Manifest.Plan{}}` or `{:error, reason}`.
  The plan holds the ordered segments (`%Segment{uri: URI.t(), duration: float()}`), the
  declared total duration, the version and the optional single key
  (`%Encryption{method: :aes_128, key_uri: URI.t(), iv: binary()}`).
- Supported shape: a version 3 media playlist with `EXT-X-ENDLIST`, finite positive `EXTINF`
  durations and ordered segment references; optionally one identity `AES-128` key with an
  explicit 16-byte IV. Relative segment and key references resolve against the effective URL
  and keep their case and query. Every resolved URL is checked with the existing
  `SoundShelf.HLS.HTTP.Destination` policy; the parser resolves no name and opens no
  connection.
- Refused instead of ignored: live (no `ENDLIST`), empty, malformed, master/variants,
  alternate renditions, key rotation or a key after the first segment, implicit or malformed
  IV, other key methods (for example `SAMPLE-AES`), other key formats, initialization maps,
  byte ranges, discontinuities and every unknown tag. Comments and descriptive standard tags
  are ignored.
- The reasons are plain atoms and never carry a URL, a host, a token or a path, so they are
  safe to log. The plan itself holds signed URLs and is internal data only.
- `backend/test/sound_shelf/hls/manifest_test.exs`: 56 focused tests with generated fixtures
  (hostnames `media.test`, `cdn.test`, `keys.test`; no real URL, key or content): plain and
  encrypted playlists, relative/root-relative/absolute references, resolution against the
  effective URL after a redirect, case and query preservation, CRLF and byte order mark
  handling, quoted attributes with punctuation, spaces after attribute commas, and the
  refusal cases with their safe reasons.
- Checks: `MIX_TEST_PARTITION=_hls mix ci` green (323 tests, credo --strict clean, no clones,
  reach OK, warnings as errors); `mix format --check-formatted` clean. No new dependency, no
  production acquisition, decryption, storage, job or endpoint work, and no source fetching.
- Known gaps for the reviewer: only version 3 is accepted (a missing or other version is
  refused with `:unsupported_version`), and a `METHOD=NONE` key declaration is refused as an
  unsupported method. The parser bounds the snapshot by its byte size; the shared request and
  byte budgets of an acquisition are enforced by the transport in Task 4, so no artificial
  segment count limit belongs here.

**Codex review fixes (independent review, all four required findings fixed):**
1. A valueless tag now has to carry exactly nothing: `#EXTM3U:garbage`, `#EXT-X-ENDLIST:garbage`
   and `#EXT-X-ENDLIST:` are refused with `:invalid_manifest`, and a descriptive tag that needs
   a value but has none (for example `#EXT-X-TARGETDURATION`) is refused as well. The tag reader
   keeps the difference between "no value" and "an empty value" and the value checks are
   explicit, so no tag without a value raises.
2. The total duration is aggregated under a guard: adding two individually finite durations of
   `1.0e308` raised an `ArithmeticError` before and is now refused with the safe atom
   `:invalid_duration`. A single duration at the edge of the finite range is still accepted, and
   a duration outside the range is refused as `:invalid_duration`.
3. The `EXT-X-KEY` attribute list is checked against a tiny allowlist (`METHOD`, `URI`, `IV`,
   `KEYFORMAT`, `KEYFORMATVERSIONS`) while the tag is read. An unknown attribute is refused with
   the new safe atom `:unsupported_attribute` instead of being collected and ignored, and
   `KEYFORMATVERSIONS` is only accepted for the first version of the identity key format
   (`"1"`); any other version is refused with `:unsupported_key_format`. The accepted attribute
   set is bounded to five names, so the quadratic accumulation is gone: a tag with 8,000 unknown
   attributes is refused in about 2 ms instead of about 816 ms.
4. The body is checked for its size, its encoding and its content before it is split into
   lines, so an oversized snapshot never reaches the line reader any more (a 20 MiB body is
   refused in well under a millisecond instead of after a full split).
- Regression tests for all four findings were written first and failed (6 of 55) before the
  fixes and pass afterwards.
- Checks after the fixes: focused suite 105 passed (55 manifest, 50 HTTP),
  `MIX_TEST_PARTITION=_hls mix ci` green (322 tests, credo --strict clean, no clones, reach OK,
  warnings as errors), `mix format --check-formatted` clean. The earlier focused count in this
  file was wrong (95 instead of 96); it is now the actual 105 after the added regression tests.
  No test was removed.

**Second review (re-review): all four production findings confirmed resolved, no new material
code defect; one required regression-test correction:**
5. The malformed-tag regression test put the malformed directive in front of the header, so the
   malformed `EXT-X-ENDLIST` case was refused for an unrelated reason and did not cover the
   value check. The test is now split: a malformed header (`#EXTM3U:garbage`) stays the first
   line, and a malformed end list (`#EXT-X-ENDLIST:garbage`, `#EXT-X-ENDLIST:`) is the sole
   closing directive after a valid header, version and segment.
   Proof by mutation: removing the `EXT-X-ENDLIST` value check from the parser makes
   `refuses a malformed end list` fail (55 of 56 pass), removing the header value check makes
   `refuses a malformed header` fail (55 of 56 pass). The parser file was restored byte
   identical after each mutation (sha1 `849c206609fe31a9ef1e8ba1524d0cd172ee0b53`). No
   production change was needed for this correction.
- Checks after the correction: focused suite 106 passed (56 manifest, 50 HTTP),
  `MIX_TEST_PARTITION=_hls mix ci` green (323 tests, credo --strict clean, no clones, reach OK,
  warnings as errors), `mix format --check-formatted` clean. The focused count in this file is
  now the actual 106 (the earlier 95 was wrong). No test was removed.

**Verify:** focused parser tests with `MIX_TEST_PARTITION=_hls`; compile with warnings as
errors; independent review and fix required findings before Task 4.
**Likely files:** `backend/lib/sound_shelf/hls/manifest.ex`, focused manifest tests.
**Dependencies:** Task 2. **Size:** Small (about 2 files).

## Task 4 — Owned standalone producer and preparation handoff

**Status:** implemented, awaiting review on `hls/standalone-producer`, stacked on reviewed/pushed
`hls/media-manifest`. No durable/job/endpoint integration.
**Acceptance:**
- [x] Sequentially fetch/decrypt supported segments through Task 2, enforce shared budgets and
      assemble bounded local input; use restricted local FFmpeg stream copy into MP3 or AAC/M4A.
      Validate expected duration/complete decode; no lossy intermediate or accepted partial audio.
      Unsupported codec/payload/encryption fails clearly. No remote reference reaches FFmpeg.
- [x] Reuse reserve -> allocate -> finish -> neutral reference. Only minimal checked owned scratch
      support if necessary; clean partial scratch/source on failure, preserve primary error,
      reservation and sibling attempts, retain complete sources. No records/jobs/publication.
- [x] Real generated MP3/AAC (including AES-128) acquire successfully, one existing preparation
      handoff smoke test per format passes, failure/cleanup/limit/isolation tests pass. Inspect
      metadata/chapters/artwork support or report a concrete blocker rather than silently waive it.

**Implementation (fresh MiniMax session):**
- `backend/lib/sound_shelf/hls.ex`: `SoundShelf.HLS.acquire/3` — a DB-free producer. It takes a
  trusted reservation and a playlist URL, fetches exactly one bounded snapshot through the Task 2
  transport, parses it with the Task 3 parser, and acquires the ordered segments of that one
  snapshot. It returns the existing neutral source reference of
  `SoundShelf.Storage.finish_source_attempt/3`; it creates no resource, job, endpoint,
  normalization or publication.
- One shared transport budget covers the manifest, the key, every segment and every redirect hop;
  the overall acquisition deadline also covers the local file work, the probe, the remux and the
  verification, and every setting has to be a finite positive integer. The segments are fetched one
  after another and appended to an owned scratch file, so a recording is never loaded into memory.
- Encryption: only the one identity AES-128 key of the snapshot, exactly sixteen bytes, with the
  explicit IV of the snapshot. The decryption uses OTP crypto in CBC mode and checks the PKCS#7
  padding itself, so a wrong key or a malformed segment fails clearly instead of decrypting into
  plausible garbage.
- The acquired recording is probed with the forced MPEG-TS demuxer, so the codec is a fact about
  the bytes: MP3 becomes an MP3 source, AAC becomes an AAC/M4A source, anything else fails with
  `:unsupported_codec`. The remux is a local stream copy into the `mp3` or `ipod` muxer with
  `-protocol_whitelist file`, a forced demuxer, an argument array and a null stdin; no remote
  manifest, key or segment reference ever reaches FFmpeg. The finished source is decoded
  completely and its decoded duration has to be plausible against the declared duration of the
  snapshot.
- The scratch is one file inside the owned attempt directory. A failure removes the scratch and
  the failed source, keeps the reservation and every sibling attempt, and keeps the primary reason
  even when the cleanup itself is refused. A complete source is retained.
- `backend/test/sound_shelf/hls/producer_test.exs`: 18 focused tests over a generated loopback TLS
  server with a generated MPEG-TS recording: unencrypted MP3, encrypted AAC, the preparation
  handoff for both formats, and the refusals for an insecure URL, a live snapshot, a short key, a
  wrong key, a malformed padding, a missing segment, an unsupported codec, a wrong declared
  duration, the segment limit, the shared request and byte budgets, an invalid setting, a refused
  cleanup and a sibling attempt.
- `backend/test/support/media_fixtures.ex`: the real MPEG-TS recording fixture, the AES-128 helper
  and the completed media playlist builder. `backend/test/support/tls_fixture.ex`: the generated
  authority is now generated once, because two test files that asked for it at the same time
  replaced each other's trusted authority and made the server present a leaf the client did not
  trust. `SoundShelf.Storage` was not changed.
- Checks: `MIX_TEST_PARTITION=_hls mix ci` green (341 tests, credo --strict clean, no clones,
  reach OK, warnings as errors), the focused HLS suite 124 tests. No new dependency, no version
  change, no database setup, reset or seed outside the repository test alias.

**Bounded compatibility check of the authorized source (safe summary only):**
The authorized recording was inspected once through the real public-HTTPS path with the ordinary
public AES key. The manifest is 1,663 bytes, a direct version-3 VOD media playlist with
`EXT-X-ENDLIST`, five ordered MPEG-TS segments and 520.93 s of declared audio; the key is an
identity AES-128 key of sixteen bytes with an explicit IV. The decrypted segments are MPEG-TS with
AAC audio at 44,100 Hz mono; the concatenated recording is 520.75 s, the local stream copy into
M4A is 521.06 s and decodes completely without diagnostics. The declared and the decoded duration
differ by 0.13 s. No URL, key, IV, manifest or source content was stored, logged or committed, and
the temporary content was removed. The full standalone acquisition of that source is Task 5.

**Known gaps for the reviewer:**
- The producer is not yet wired into a durable job, an acceptance action or an endpoint; that
  integration stays a later task by design.
- The plausible-duration bound is one second or one percent of the declared duration; the observed
  difference of the authorized source is 0.13 s.
- The supported MPEG-TS shape carries no chapters, no artwork and no usable tags, so the producer
  transfers none of them and infers none. That is stated in the module, not waived silently.
- The evidence above is a bounded compatibility check, not a full standalone acquisition of the
  authorized source, and it says nothing about publication, normalization or book completeness.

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
