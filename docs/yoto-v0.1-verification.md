# Yoto v0.1 verification — coverage trace and evidence checklist

Issue: [#177](https://github.com/benregn/sound-shelf/issues/177) · Branch: `feat/177-yoto-verify` · Traced revision: `b31604b06e7ebe823e99a6436f33b76350d158d1`

**Scope and gate status.** This file is the automated part of the #177 verification gate. No real Yoto service was contacted, no real Yoto account was read or modified, and no live delivery was performed for this document. The operator-approved live run is a separate gate: every live item below is marked **PENDING (operator)** and nothing in this document authorizes it.

- **Automated gate:** CLOSED at the traced revision — full regression green, trace complete, gaps either closed or explicitly recorded.
- **Live gate:** PENDING — awaiting coordinator preflight, operator approval, and the operator-run session.

**Predecessor status at the traced revision.** Send (#172), failure/retry and operator recovery (#174), and saved cover (#175) are all in the ancestry of `b31604b` (`93aaae8`/`7b2be55`/`1de1cbe` and their fixes; `3114c7a`/`509b2d8`/`3e080da`; `c24a355`/`4c65f0a`/`e6b8b70` respectively). The operations/runbook checkpoint #176 is CLOSED on GitHub; the tested recovery procedure in `backend/docs/yoto.md` is the one rehearsed in §4.

## 1. Automated gate evidence

All commands run from `backend/` in the repository-pinned devenv environment with project-local Postgres (`devenv up`), `ffmpeg version 8.1.3` and `ffprobe version 8.1.3` confirmed on PATH. Test storage and credentials are synthetic and test-owned.

| Check | Command | Result | Seed / notes |
|---|---|---|---|
| Focused Yoto suite | `mix test test/sound_shelf/yoto test/sound_shelf_web/controllers/yoto_auth_controller_test.exs test/sound_shelf_web/live/yoto_live/settings_test.exs test/sound_shelf_web/live/audiobook_live test/sound_shelf/library/oban_config_test.exs test/sound_shelf/library/import_worker_test.exs` | **passed** (exit 0) | see §1.1 for final counts |
| Compile | `mix compile --warnings-as-errors` | **passed** | step of `mix ci` |
| Assets | `mix assets.build` | **passed** (exit 0) | tailwind + esbuild |
| Full regression | `mix ci` | **passed** at `b31604b` | 979 tests passed, seed 205206; includes `format --check-formatted`, `node --test test/js/*_test.mjs`, `credo --strict`, `ex_dna --max-clones 0`, `reach.check --arch --smells` |

### 1.1 Run log, failures and reruns

Recorded honestly per plan; newest runs first.

1. `2025-12-18` — full `mix ci` inside the pre-commit hook of `b31604b`: **979 passed, 0 failed**, seed 205206, exit 0 (compile, format, test, JS hooks, credo, ex_dna, reach all green). This is the authoritative regression result at the traced revision.
2. Same day — focused suite at `b31604b`: 364 passed, 0 failed, seed 60276, exit 0 (§1.2).
3. Same day — earlier full-suite run on the pre-commit working tree (content identical for the traced files): 978/979 with one `Postgrex.Error 40P01 (deadlock_detected)` inside `show_test.exs:96` ("never reports an acquisition stage for an upload"), a parallel-sandbox deadlock flake in a library import test unrelated to Yoto delivery. Recorded as a flake; the authoritative rerun at `b31604b` passed 979/979 with no deadlock.
4. Same day — initial focused run on the unmodified `e6b8b70` tree: **254/341 passed, 87 failed**, every failure `{:error, :staging_failed}` from tests using the configured test storage root. Root cause: the git-ignored `backend/tmp` parent does not exist on a fresh worktree, and the storage validator refuses a root whose ancestors do not exist (so the root cannot even be created). Fixed in `test/test_helper.exs` at `b31604b` by provisioning the parent directory in test setup; this is a test-infrastructure fix only, no application behavior changed. Pre-fix failure recorded here because it is exactly the kind of environment-dependent red gate the verification must not hide.

### 1.2 Focused suite counts

Final focused run at `b31604b` (command in §1): **364 passed, 0 failed**, seed 60276, exit 0 — 341 tests in the yoto/web/oban-config paths plus 23 in `import_worker_test.exs` carrying the closed D9 assertion (G-01).

## 2. Coverage trace — connection cases C1–C5

Method: cases enumerated from **Acceptance cases** in `SPEC-yoto-connection.md`; compound criteria split into subclaims. Every entry maps to exact test(s) by path and quoted name at the traced revision. Status vocabulary: **passed (controlled)** = automated test asserts the subclaim against controlled fixtures and passes at the traced revision; **partial** = some subclaims lack an automated assertion, explained per entry; **gap** = no automated coverage; **observation-only** = cannot be automated by nature, recorded for the live review.

Path abbreviations: `Y/` = `backend/test/sound_shelf/yoto/`; `W/` = `backend/test/sound_shelf_web/`; `L/` = `backend/test/sound_shelf/library/`.

### C1 — Configuration — **passed (controlled)**

*Missing configuration leaves the rest of SoundShelf usable; invalid partial configuration refuses Yoto use; modified ciphertext and wrong key fail closed without plaintext fallback.*

| Subclaim | Test(s) | Status |
|---|---|---|
| Absent/partial/malformed config rejected without raising | `Y/credentials_test.exs` — "configuration is absent only when all values are unset", "configuration rejects malformed containers and members without raising", "valid configuration preserves strings and decodes only canonical 32-byte keys" | passed (controlled) |
| Unsafe/unsupported callback forms rejected | `Y/credentials_test.exs` — "redirect policy rejects unsafe or unsupported callback forms"; `W/controllers/yoto_auth_controller_test.exs` — "connect with a mismatched callback path is rejected as invalid configuration" | passed (controlled) |
| Crypto primitives authenticate; silent bounded failure on bad input | `Y/credentials_test.exs` — "Cloak bytes authenticate with fresh IVs and bounded silent failures" | passed (controlled) |
| Wrong key / tampered ciphertext fails closed, no plaintext fallback | `Y/credential_boundary_test.exs` — "tampered ciphertext raises the wrapped credential error, not plaintext", "a foreign ciphertext raises the wrapped credential error, not plaintext", "malformed stored Base64 raises the wrapped decode error, not plaintext"; `Y/credentials_test.exs` — "a real bad-key crypto fault is bounded and silent in an isolated vault", "independent VMs reload runtime keys and authenticate only with the same key" | passed (controlled) |
| **Import and download stay usable with Yoto absent/partial/invalid** | `Y/credentials_test.exs` — "the real application remains isolated with absent/partial/invalid/valid Yoto configuration" (four scenarios): starts the real application in an isolated child VM, stages a real upload, asserts the import job commits, publishes the master, serves `GET /audiobooks/:id/download` with the correct media type and exact bytes, and asserts zero unexpected HTTP — the explicit import/download assertion the plan requires, not just settings unavailability | passed (controlled) |
| Settings unavailable with missing/invalid config | `W/live/yoto_live/settings_test.exs` — "missing configuration shows Unavailable and no action", "invalid configuration shows Unavailable even with a stored row", "a callback path the routes do not serve is Unavailable, however valid otherwise" | passed (controlled) |
| Key rotation/loss documented behavior — vault restart races bounded | `Y/credentials_test.exs` — "normal and shutdown stop races return bounded unavailability", "child-output assertion failures never retain raw output", "AshCloak encrypts a private pair and only explicitly loads decrypted values", "real runtime configuration is data-only and clears removed values in test and production" | passed (controlled) |

### C2 — OAuth — **passed (controlled)**

*Correct session-bound PKCE and grants establish one connection; missing/mismatched/expired/replayed state or callbacks, denied consent, invalid responses, and missing grants do not establish a partial connection.*

| Subclaim | Test(s) | Status |
|---|---|---|
| Initiation is POST+CSRF only; redirect carries exact authorization fields (S256 challenge, audience, scopes, exact registered redirect) | `W/controllers/yoto_auth_controller_test.exs` describe "initiation" — "GET cannot initiate the flow", "POST without a CSRF token is rejected by the real check", "connect redirects to the provider with the authorization fields", "connect values are independent randoms, never derived from the request", "connect with missing configuration is rejected before any redirect", "connect with partial configuration is rejected" | passed (controlled) |
| Exchange once server-side; encrypted row written; clean redirect; no client secret; verifier matches challenge | `W/controllers/yoto_auth_controller_test.exs` describe "successful connection" — "exchanges once, writes one encrypted row and redirects clean", "reconnect replaces the tuple atomically and clears the reconnect flag" | passed (controlled) |
| State session-binding: no session, mismatched, cross-session, expired, replayed, concurrent-duplicate | `W/controllers/yoto_auth_controller_test.exs` describe "state matching" — all six tests including "an expired attempt never exchanges", "a replayed callback never exchanges twice", "a concurrent duplicate callback exchanges exactly once" | passed (controlled) |
| Denial/malformed callbacks terminal, no partial commit; denial consumes the attempt | describe "terminal denial and malformed callbacks" — "denial exchanges nothing, stores nothing and gives safe feedback", "denial consumes the attempt: a later code with the same state fails", "a provider error other than denial is a plain failure", "a matched callback with neither code nor error is terminal and exchanges nothing", "an error alongside a code never exchanges", "a non-scalar error key never exchanges, even alongside a code" | passed (controlled) |
| Upstream/response validation; missing grants refuse before any write; additional valid grants stored | describe "upstream and response validation" — "syntactically valid additional grants are confirmed and stored", "a provider rejection or error fails the connection without a row", "a transport timeout fails the connection without a row", "invalid token fields fail closed", "malformed and non-object token responses fail closed", "a vault-gate refusal before the save leaves the previous tuple and flag untouched"; `Y/connection_test.exs` — "rejects missing required grants and wrong shapes before any write", "stores valid scopes as given: order, duplicates and unknown grants preserved" | passed (controlled) |

### C3 — Persistence and privacy — **partial** (one subclaim inspection-verified, one component-tested)

*Token pair replaced atomically and survives restart; database values encrypted; public reads, browser responses, jobs, logs, telemetry contain no credentials; production disables the automatic Ecto query log.*

| Subclaim | Test(s) | Status |
|---|---|---|
| Encrypted storage, no plaintext column, sensitive/private fields | `Y/connection_test.exs` describe "schema" — all four tests incl. "raw SQL refuses a second slot, a nonconstant slot, and a null slot" | passed (controlled) |
| Atomic replacement, rollback, no partial publish | `Y/connection_test.exs` describe "save_connection" — "stores one opaque row the safe calc decrypts to the same pair", "replaces the whole tuple atomically and keeps the row id", "a failed save leaves the previous tuple byte-for-byte and keeps the flag", "a failed first save leaves no row", "a post-write failure rolls back the upsert and preserves the stored tuple", "clears reconnect-required on a successful save", "reconnect saves over unreadable ciphertext without decrypting it" | passed (controlled) |
| Public reads expose no credentials; status read selects only id + flag | `Y/connection_status_test.exs` — all five tests incl. "the read selects only id and the flag and never mutates the row", "damaged stored credential data does not change the persisted flag", "the read does not consult configuration or vault readiness" | passed (controlled) |
| Browser responses carry no secret material; OAuth fields filtered in request logs | `W/controllers/yoto_auth_controller_test.exs` describe "privacy" — "request-parameter filtering covers the OAuth fields in request logs", "the callback redirect and the settings page carry no secret material" | passed (controlled) |
| Jobs carry no credentials (ID-only) | `Y/delivery_worker_test.exs` — "the committed job is serial, ID-only and single-attempt" (args exactly `%{"delivery_id" => id}`) | passed (controlled) |
| Logs/telemetry: SQL log renders ciphertext not plaintext; refresh never logs token material; signed query + bearer canaries never in errors/logs | `Y/sql_log_privacy_test.exs` — "the save logs ciphertext instead of plaintext tokens when SQL logging is enabled"; `Y/access_token_test.exs` — "a refresh never logs plaintext token material"; `Y/client_test.exs` describe "privacy" — "signed query and bearer canaries never appear in errors or logs"; `Y/credential_boundary_test.exs` — guarded read/write suite | passed (controlled) |
| Guarded credential boundary; rejected values never echo plaintext | `Y/credential_boundary_test.exs` — describes "guarded write"/"guarded read" complete, incl. "upstream: rejected argument values are echoed into the returned error" (documenting the bounded, inspected shape) | passed (controlled) |
| **Production disables the automatic Ecto query log** | Config fact `log: false` at `config/runtime.exs` (repo config, production branch) — **inspection-verified at the traced revision, not test-asserted**; the privacy property itself is automated (the sql-log test proves that even with query logging enabled, stored params are ciphertext) | **partial** — config flag not test-asserted; see gap log G-03 |
| **Token pair survives restart** | No automated full-application-restart test exists. Component coverage: row round-trips in Postgres (`connection_test.exs`), vault restarts reload the key mid-suite (`test/support/yoto_vault_fixture.ex` restarts the Vault child in the real supervisor; `Y/access_token_test.exs` — "a failed save leaves the row marked and the old refresh token is never resent" restarts the Vault child in the real supervisor and re-reads the connection afterwards), and independent-VM key compatibility (`Y/credentials_test.exs` — "independent VMs reload runtime keys and authenticate only with the same key"). Persistence is therefore component-tested, not restart-tested; the real restart with the same DB/storage/key is part of the operator live run (§5 item 7) | **partial** — see gap log G-02 |

### C4 — Refresh — **passed (controlled)**

*Unexpired credentials reused; serial refresh saves rotated pair before use; invalid/ambiguous rotation or failed save requires reconnection; provider independent of delivery.*

| Subclaim | Test(s) | Status |
|---|---|---|
| Unexpired reused; expired/margin refreshed once; rotated pair saved before use | `Y/access_token_test.exs` — "an unexpired token is reused without contacting the provider", "an expired token is refreshed once and the rotated pair is saved before use", "a token inside the expiry margin is refreshed" | passed (controlled) |
| Refused/ambiguous rotation marks row, old pair never resent | `Y/access_token_test.exs` — "a refused refresh marks the row, keeps the old pair and never resends it", "ambiguous or malformed rotations mark the row once without retrying", "a failed save leaves the row marked and the old refresh token is never resent" | passed (controlled) |
| No row / marked row / missing config fail closed as reconnect-required/unavailable | `Y/access_token_test.exs` describe "no usable connection" — all three tests | passed (controlled) |
| Reconnect replaces pair and clears mark without refresh | `Y/access_token_test.exs` — "reconnecting replaces the pair and clears the mark without any refresh" | passed (controlled) |
| Bounded consumer behavior at the delivery boundary | `Y/delivery_worker_test.exs` — "an expired refresh is sent once and a refusal fails as reconnect-required", "a marked connection fails as reconnect-required before media calls", "an unusable credential vault fails as connection-unavailable before media calls" | passed (controlled) |
| Provider independence from delivery | Structural: refresh path lives in `backend/lib/sound_shelf/yoto/{access_token,connection,token_client}.ex` and is exercised by connection-only test setup above; no delivery resource involvement in any access-token test | passed (controlled) |

### C5 — Settings — **partial** (keyboard/viewport is observation-only)

*Settings renders connection states and explicit Connect/reconnect actions incl. failure feedback, keyboard-accessible desktop/mobile controls, independent of delivery.*

| Subclaim | Test(s) | Status |
|---|---|---|
| All four states render with correct action visibility | `W/live/yoto_live/settings_test.exs` describe "connection states" — all eight tests incl. semantic assertions on the POST form action, CSRF hidden input, exact button names "Connect Yoto"/"Reconnect Yoto", and mutual exclusion | passed (controlled) |
| Bounded fixed feedback for success/denial/failure | describe "callback feedback" — all three tests | passed (controlled) |
| Revisit reads persisted status without network/delivery | describe "revisiting" — "a revisit reads the persisted status without any network or delivery" | passed (controlled) |
| Independence from delivery | Settings tests install no delivery rows and perform no delivery; controller initiation tests likewise | passed (controlled) |
| **Keyboard reachability/activation and desktop/mobile rendering** | PhoenixTest asserts DOM structure, not keyboard focus order or viewport rendering. **Not automated — observation-only**, assigned to the pre-live local browser review (§5 pre-flight note and gap log G-04) | observation-only |

## 3. Coverage trace — delivery cases D1–D9

Cases enumerated from **v0.1 acceptance cases** in `SPEC-yoto-delivery.md`.

### D1 — Eligibility — **passed (controlled)**

| Subclaim | Test(s) | Status |
|---|---|---|
| Ready owned supported master accepted; ID-only input | `Y/delivery_test.exs` — "accepts one eligible ready audiobook and enqueues its ID-only delivery job", "acceptance exposes the audiobook ID as its only ordinary input", "delivery eligibility is read-only and reports a non-ready book" | passed (controlled) |
| Processing/failed/missing/malformed books refused | `Y/delivery_test.exs` — "refuses a book that is processing or failed without a row or job", "missing and malformed audiobook IDs are not found" | passed (controlled) |
| Unsafe/unavailable/foreign-owned/symlinked/empty masters refused (ownership assertions incl. `.sound-shelf-owner` marker) | `Y/delivery_test.exs` — "unsafe or unavailable masters are refused with the bounded master error", "a master disappearing before probing fails safely without a write", "an unknown file size is a bounded master refusal before probing" | passed (controlled) |
| Corrupt/unsupported media refused via real probe | `Y/delivery_test.exs` — "corrupt media uses the bounded invalid media refusal" (plus unsupported-media probe cases in "duration boundaries and malformed probe results refuse without rounding") | passed (controlled) |
| Duration: finite positive < 3600 s, exactly-3600 refused, no rounding, malformed probe shapes refused | `Y/delivery_test.exs` — "duration boundaries and malformed probe results refuse without rounding" (13 boundary/malformed cases incl. 3600, 3600.0, 3600.000001, 0.0, negative, nil, string, NaN, infinity atoms) | passed (controlled) |
| Size: exact boundary semantics at 100,000,000 bytes | `Y/delivery_test.exs` — "size uses the real file size with exact boundary semantics" (exact-size accepted, +1 refused) | passed (controlled) |
| Worker rechecks the file before upload (no second FFprobe; re-resolution via `Library.master_download` + stat) | `Y/delivery_worker_test.exs` — "a master removed after acceptance fails before any remote call", "a master removed before streaming fails without reaching polling or creating", "a master that grows beyond the byte ceiling fails as too large" | passed (controlled) |
| User-facing refusal/recheck | `W/live/audiobook_live/show_test.exs` — "an oversized master is ineligible with a bounded reason", "acceptance rechecks a master removed after the page was opened" | passed (controlled) |

### D2 — Durable acceptance — **passed (controlled)**

| Subclaim | Test(s) | Status |
|---|---|---|
| Row + job commit together or neither | `Y/delivery_test.exs` — "a refused job insertion rolls acceptance back", "database constraints enforce identity, status, failure code and playlist bounds" | passed (controlled) |
| Missing/reconnect-required connection refuses acceptance | `Y/delivery_test.exs` — "acceptance refuses missing and marked connections" | passed (controlled) |
| Double clicks, concurrent tabs, repeated action calls cannot duplicate | `Y/delivery_test.exs` — "repeated acceptance is refused without another row or job", "repeated acceptance stays duplicate when the master is unavailable", "repeated acceptance stays duplicate when disconnected, even for a failed row", "repeated acceptance is refused for every persisted delivery status"; `Y/delivery_concurrency_test.exs` — "independent acceptance transactions produce exactly one row and one job"; `W/live/audiobook_live/show_test.exs` — "a second open session follows acceptance and a stale click cannot duplicate the job", "a refusal disappears behind the persisted delivery accepted in another tab" | passed (controlled) |
| Replayed jobs perform no competing create | `Y/delivery_worker_test.exs` — "reopening the same job and replaying a terminal job send no further requests", "non-pending replay and a competing prior claim perform no remote work"; `Y/delivery_test.exs` — "only one caller can claim creation from pending", "create claims are refused outside pending and insert no job", "concurrent create claims have exactly one winner"; `Y/delivery_concurrency_test.exs` — "independent create claims have exactly one winner" | passed (controlled) |
| **Browser closure does not stop the accepted job** | `W/live/audiobook_live/show_test.exs` — "delivery is reread from the database when the page is reopened before and after the job": explicitly `GenServer.stop`s the accepting LiveView (verified dead) before draining, then stops the reopened pending view so the terminal notification is missed, and a fresh mount rebuilds from the database. The accepting LiveView process genuinely ends before the drain — this is process death, not mere navigation | passed (controlled) |
| **Restart cannot create competing deliveries** | Component coverage: delivery row and job are Postgres rows (uniqueness-enforced identity), the `pending → creating` atomic claim is the dispatch guard, and replay after terminal/unknown states is inert (tests above). No automated application-restart test exists — same partial as C3, recorded once in gap log G-02; the operator restart in the live run supplements it | **partial** — see G-02 |
| ID-only job arguments | `Y/delivery_worker_test.exs` — "the committed job is serial, ID-only and single-attempt" (asserts `queue: yoto`, `max_attempts: 1`, args exactly `%{"delivery_id" => id}`) | passed (controlled) |

### D3 — Media upload — **passed (controlled)**, one TLS note

| Subclaim | Test(s) | Status |
|---|---|---|
| Upload-URL request carries exact SHA256 of the real master bytes and safe filename | `Y/client_test.exs` — "requests an upload URL with the checksum and encoded safe filename"; `Y/delivery_worker_test.exs` — `assert_upload_request` recomputes SHA256 from the on-disk master and matches the query inside "drains the real job through upload, polling and one playlist create" | passed (controlled) |
| PUT streams exact original bytes with trusted media type, length, and **no bearer token** to the signed host | `Y/client_test.exs` describe "put_master/4" — "streams the master bytes with its media type, length and no bearer token", "accepts every 2xx response and rejects redirects without following them", "rejects unsafe destinations before opening the master", "upload rejections and transport failures are bounded"; `Y/delivery_worker_test.exs` — `assert_put_request` compares `request.body` byte-for-byte with the master file (no conversion) | passed (controlled) |
| Real transport exercised end-to-end | `Y/client_test.exs` — "uses the real Finch transport for an upload-url request", "streams the master bytes through the real Finch transport": real TLS handshake to a local HTTPS server (`test/support/yoto_transport_server.ex`, generated CA/cert) through Req's real Finch adapter (`test/support/yoto_finch_rewrite_adapter.ex`), proving the exercised path uses verified TLS with the pinned CA succeeding | passed (controlled) |
| **TLS rejection negative assertion** | No test asserts that an untrusted certificate/hostname is rejected; the rewrite pins the test CA, so verification succeeding is proven, but rejection is not. Per plan instruction this is **marked, not claimed**: the lack of a direct security assertion is recorded rather than silently implying full TLS coverage | **partial** — see gap log G-05 |
| Null upload URL reuses upload ID, no PUT | `Y/client_test.exs` — "an explicit null upload URL reuses the upload ID without requiring a PUT"; `Y/delivery_worker_test.exs` — "checksum reuse skips PUT but still validates the transcode and creates once", "checksum reuse applies the same transcode validation" | passed (controlled) |
| Unsafe signed destinations rejected (http, userinfo, non-443 port, empty host, fragment); redirects never followed | `Y/client_test.exs` — "unsafe signed destinations are rejected before use", "redirects are not followed and do not issue a second request", "missing and malformed upload envelopes fail closed" | passed (controlled) |
| Bearer never forwarded to signed host | `Y/delivery_worker_test.exs` — `assert_put_request` asserts `request.authorization == nil`; `Y/client_test.exs` — same-named describe test | passed (controlled) |
| No local conversion | Byte-identity assertions above (`assert_put_request` body equality; SHA256 of master matches upload-url query) | passed (controlled) |

### D4 — Transcoding — **passed (controlled)**

| Subclaim | Test(s) | Status |
|---|---|---|
| `loudnorm=false` supplied | `Y/client_test.exs` — "polls with loudnorm disabled until a complete ready result"; `Y/delivery_worker_test.exs` — asserts `poll.query == %{"loudnorm" => "false"}` in every successful drain | passed (controlled) |
| Pending/incomplete keep polling; ready completes; bounded backoff, Retry-After integer+date, cap, deadline | `Y/client_test.exs` describe "await_transcode/2" — "incomplete but well-formed transcode results keep polling until complete", "waits at least a Retry-After integer and applies the backoff cap", "parses a Retry-After HTTP date and ignores invalid headers", "times out without another call when the server wait cannot fit the deadline", "does not accept a result returned after the overall deadline", "4xx responses are rejected while 5xx responses remain inside the bounded poll" | passed (controlled) |
| Malformed/rejected results fail closed | `Y/client_test.exs` — "missing or malformed transcode fields fail closed instead of polling forever", "present but invalid partial media information fails immediately"; `Y/delivery_worker_test.exs` — "malformed, rejected and over-limit transcodes fail before create", "transcode deadline exhaustion is a terminal timeout before create" | passed (controlled) |
| Returned size/duration validated against limits; over-limit prevents create | `Y/client_test.exs` — "returned media limits and representations are exact" (duration 0/3600, fileSize 0/100,000,001/fractional refused; boundary-valid accepted) | passed (controlled) |
| Format/channel validation at client boundary | Same test: channels numeric `1`/`2` normalized to `"mono"`/`"stereo"`, string representations accepted unchanged, numeric `3` refused, unsupported format refused | passed (controlled) |

### D5 — Playlist creation — **passed (controlled)**

| Subclaim | Test(s) | Status |
|---|---|---|
| No `cardId`; exactly one chapter, one `audio` track; `trackUrl: "yoto:#<transcodedSha256>"`; returned duration/fileSize/format/channels used | `Y/client_test.exs` — "posts one create without a cardId and accepts only a valid returned card id"; `Y/delivery_worker_test.exs` — `assert_create_payload` inside "drains the real job through upload, polling and one playlist create": exact chapter/track shape, `"yoto:#" <> transcoded_hash`, `"channels" => "stereo"`, `"format" => "aac"`, duration 59.5, fileSize 1,536,000 | passed (controlled) |
| Returned `cardId` validated; malformed success bodies ambiguous, never retried | `Y/client_test.exs` — "invalid returned card IDs and malformed success bodies are ambiguous", "5xx, rejection, redirect and timeout are ambiguous and never retried" | passed (controlled) |
| Association validated and saved before success | `Y/delivery_worker_test.exs` — "completion writes the validated card and exact title in one delivered update", "terminal transitions require their persisted source state and validate the association" | passed (controlled) |
| Long/Unicode titles bounded to 140 without changing library title | `Y/delivery_worker_test.exs` — "a long Unicode title is bounded without changing the library title" (combining marks + emoji; playlist title ≤ 140, library title untouched, chapter/track titles match) | passed (controlled) |

### D6 — Cover (#175) — **passed (controlled)**

| Subclaim | Test(s) | Status |
|---|---|---|
| One authenticated fixed-origin POST of saved bytes/MIME with exact conversion query; returned media URL becomes `metadata.cover.imageL` on the single create | `Y/delivery_worker_test.exs` — "saved cover bytes are uploaded once and enrich the single create": cover POST to `api.yotoplay.com/media/coverImage/user/me/upload` with `autoconvert=true&coverType=default`, bearer auth, saved JPEG bytes and media type, exactly once, before the one create carrying `metadata.cover.imageL`; `Y/client_test.exs` describe "upload_cover/3" — "posts the cover bytes with the saved media type and the exact conversion query", "passes the saved PNG media type through unchanged" | passed (controlled) |
| Zero original-URL refetch | Same worker test: asserts the encoded create never contains the `cover_image_url` canary and no unexpected provider request occurs; the cover canary URL is distinct per fixture (`test/support/yoto_delivery_fixture.ex`) | passed (controlled) |
| Absent/unreadable/refused cover → audio-only success, no retried audio, no stored failure/warning | `Y/delivery_worker_test.exs` — "a missing cover skips the upload and delivers audio-only with a bounded warning" (log-only `yoto_delivery_cover_skipped`, `failure_code == nil`, delivered), "an unreadable cover skips the upload and delivers audio-only", "a refused cover upload still delivers audio-only in the same single create", "an unexpected cover read shape degrades to audio-only instead of raising"; each asserts no cover key in create, no second audio upload, no stored failure | passed (controlled) |
| Malformed/transport cover-upload responses bounded; non-allowlisted media type refused without a request | `Y/client_test.exs` — "client errors, server errors and transport errors use bounded reasons", "malformed success bodies and missing or unusable media URLs fail closed", "redirects are not followed and do not issue a second request", "a media type outside the backend allowlist is refused without a request" | passed (controlled) |
| Delivered covered job replay inert; library cover state untouched | `Y/delivery_worker_test.exs` — "a delivered covered job replays with zero further requests"; cover enrichment test asserts `cover_path`/`cover_error` unchanged | passed (controlled) |
| Live retention of the cover in the real playlist | **PENDING (operator)** — live evidence item, §5 item 5; a fallback does not verify live retention | pending |

### D7 — Duplicate safety and recovery — **passed (controlled)**

| Subclaim | Test(s) | Status |
|---|---|---|
| Active/delivered identity cannot resend; same-row safe retry; active-job and rollback guards | `Y/delivery_test.exs` — retry suite complete: "retry moves the same failed row back to pending and enqueues one job", "terminal job history and absent job history both permit retry", "an old active job still blocks retry because uniqueness has no time window", "every active job state blocks retry and preserves the failed row", "retry refuses rows that are not failed", "retry reruns media eligibility before opening the transaction", "retry refuses when the stored connection is missing/requires reconnect", "a refused job insertion rolls retry back", "two callers that race one failed delivery create only one retry job"; `Y/delivery_concurrency_test.exs` — "independent stale retries have exactly one winner" | passed (controlled) |
| Timeout/crash/lost-write across the create boundary blocks blind retry; replay never clears the guard or duplicates | `Y/delivery_worker_test.exs` describe "post-claim ambiguity" — all five tests: "a create timeout records unknown and blocks clicks, retry and replay", "a lost create reply records unknown and blocks another create", "a malformed successful create response records unknown", "a crash after the claim leaves creating without a fake outgoing create", "a failed local association update records unknown after a valid create" | passed (controlled) |
| UI blocks uncertain Send/Retry incl. stale events | `W/live/audiobook_live/show_test.exs` — "an unknown delivery warns without retry and a delivered delivery shows escaped association", "neither a send nor a retry event can bypass an uncertain delivery", "a crashed delivery job turns the open page uncertain without a reload", "an orphaned executing delivery job rescued by Lifeline turns the open page uncertain", "a stopped creating delivery is uncertain on open and after a reload", "an unknown delivery stays uncertain after a reload" | passed (controlled) |
| **Controlled-provider rehearsal A: lost reply, confirmed in the app, attached by hand** | `Y/delivery_recovery_test.exs` describe "rehearsal: the playlist exists" — "lost reply, confirmed in the app, attached by hand": exactly one create recorded at the controlled provider, transport-closed reply, row `unknown`; both actions refuse while the job is active; original job verified terminal; `:attach_confirmed_playlist` writes the exact ID/title with **no provider call and no job**; replay inert; one total create | passed (controlled) — see §4 |
| **Controlled-provider rehearsal B: crash at create entry, confirmed absence, one replacement job** | describe "rehearsal: no playlist exists" — "crash at create entry, confirmed absence, one replacement job": zero creates recorded, row stuck `creating`, discard terminal, unconfirmed retry refused, `:retry_after_confirmed_absence` with `confirm_no_playlist: true` commits one replacement job on the same row, replacement drains with exactly one total create; plus "an inconclusive observation leaves the row blocked" | passed (controlled) — see §4 |
| Guard refusals incl. attach-vs-retry race | describe "guard refusals" — all nine tests incl. "both actions refuse every active job state, however old, without a write", "an attach cannot overwrite an existing association", "a stale record cannot attach or retry after the row moved on", "neither action accepts a caller-controlled status or association"; `Y/delivery_concurrency_test.exs` — "independent attach and absence retry on one uncertain record have exactly one winner" | passed (controlled) |

### D8 — Detail page — **passed (controlled)**, keyboard/viewport observation-only

| Subclaim | Test(s) | Status |
|---|---|---|
| Acceptance disables Send; terminal states fixed presentation; no active control when outstanding | `W/live/audiobook_live/show_test.exs` — "Send drains the real job and renders the stored playlist association", "failed unknown and delivered states have fixed presentation and no active Send", "a creating delivery keeps the same bounded pending presentation"; `W/live/audiobook_live/yoto_panel_test.exs` — "the delivery presentation is exactly one value", "send and retry controls are exclusive to their presentations" | passed (controlled) |
| Success shows stored association (escaped); failure/unknown bounded actionable text | `W/live/audiobook_live/show_test.exs` — "an unknown delivery warns without retry and a delivered delivery shows escaped association", "each failure code renders its fixed bounded reason", "an absent failure code falls back to the fixed generic reason without diagnostics"; `yoto_panel_test.exs` — "failure copy is fixed and unknown codes fall back", "refusal copy is fixed and competing acceptances stay silent", "the settings link follows connection failures and connection retry refusals" | passed (controlled) |
| Reload/reopen rebuilds persisted state; stale tabs can't duplicate; settlement notification is ID-only with fresh read | `W/live/audiobook_live/show_test.exs` — "delivery is reread from the database when the page is reopened before and after the job", "a retry accepted in one tab removes the control in the other", "a stale or repeated retry event cannot duplicate the replacement job", "a delivery message for another audiobook does not change this page", "a delivery read failure fails closed instead of looking sendable"; `Y/delivery_job_events_test.exs` — full settlement-notification suite incl. "a publication failure does not prevent the next settlement announcement", "a Lifeline discard on the delivery queue announces the settled delivery", isolation of malformed/foreign events | passed (controlled) |
| **No progress UI** | Structural assertion: presentation is exactly one of five values (`yoto_panel_test.exs`), "a creating delivery keeps the same bounded pending presentation" — no percentage, stage label, elapsed time, or progress screen exists to test; grep-verified absence of such markup in the panel component at the traced revision | passed (controlled) |
| Keyboard/desktop/mobile controls | Same as C5 — **observation-only** for the pre-live browser review | observation-only — G-04 |

### D9 — Isolation — **passed (controlled)**

| Subclaim | Test(s) | Status |
|---|---|---|
| Delivery outcomes leave library/master/download/import unchanged | `Y/delivery_test.exs` — "acceptance, refusal and retry leave library state, master and import jobs unchanged" (snapshots 15 audiobook fields + master bytes + import job count); `Y/delivery_worker_test.exs` — import job count asserted unchanged across successful and failed drains; `W/live/audiobook_live/show_test.exs` — "a real failed drain reports failure and preserves the library" | passed (controlled) |
| Own queue; one consumer per queue | `L/oban_config_test.exs` — "configures one imports and one Yoto consumer and rescues jobs stuck for 24 hours" (asserts `queues == [imports: 1, yoto: 1]`), "boots the application queue in manual mode against the application repo" | passed (controlled) |
| **No import completion enqueues a delivery** | `L/import_worker_test.exs` — "publishes a verified master and clears the checked source" now asserts after each completed import: no job exists on the `yoto` queue and the job table holds exactly the import jobs (`jobs + 1`). **This assertion did not exist before this trace — added at `b31604b`** (queue configuration alone never proved no auto-send) | passed (controlled) — gap closed in this issue |

## 4. Controlled-provider recovery rehearsal evidence

Both rehearsals ran against the controlled provider stub (`test/support/yoto_provider_stub.ex` — Req.Test boundary), never by injecting a real-account failure. Fake identities only; the actions are the documented runbook actions from `backend/docs/yoto.md` (`:attach_confirmed_playlist`, `:retry_after_confirmed_absence`); no job/row edits, no manual provider replay. Result at the traced revision: **passed (controlled)** as part of the focused suite.

| Rehearsal | Facts established by the test |
|---|---|
| **A — lost reply, confirmed in the app, attached by hand** (`Y/delivery_recovery_test.exs`) | One recorded create at the controlled provider; reply transport-closed; row `unknown`, no association. Both recovery actions refuse `:active_job` while the job is active, without writes. Original job verified terminal (discarded) before action. Attach writes the exact confirmed `cardId`/title → `delivered`, with zero further provider requests and zero new jobs (total jobs for the delivery stay 1). ID-only change notification published after commit. Reinserted/replayed job inert — no second create. |
| **B — crash at create entry, confirmed absence, one replacement job** (same file) | Crash before dispatch: zero creates recorded; row stuck `creating`; original job discarded, never rerun. Missing/false confirmation refused without write. With `confirm_no_playlist: true` and the job terminal, exactly one replacement job on the same row (`%{"delivery_id" => id}`, total jobs become 2); the replacement drains through the controlled success path with exactly one total create across both attempts. The inconclusive-observation variant leaves the row blocked with ordinary retry refused. |

## 5. Live-run sanitized evidence checklist — **PENDING (operator)**

Authorization reminder: spec approval is not delivery approval. Every item in this section is pending the coordinator+operator preflight and the operator-run session. Nothing here may be filled from controlled tests — controlled results are traced in §2–§4 and must not be copied into this section. Label every observation `controlled`, `real provider`, or `not observed`; keep authorization records distinct from test results.

### 5.0 Pre-flight operator confirmations (before any real operation)

| # | Confirmation | Owner | Status |
|---|---|---|---|
| P-1 | **Fixture choice:** operator selects one rights-cleared short audiobook or generated spoken fixture recognizable by ear — new ready book, saved non-sensitive cover preferred, approved MIME/codec, duration well under 3,600 s, source well under 100,000,000 bytes, no prior local association or active delivery. Readable owned master verified; SHA256 of the master computed locally before Send. If a real PUT is required, fixture bytes not previously sent; unexpected checksum reuse is logged as reuse, not a reason to upload a second file | operator | **PENDING** |
| P-2 | **Callback registration verified** in the developer portal with the coordinator before login: correct public client, exact deployed redirect URI (scheme/host/port/path, no wildcard assumption), reachable from the operator's browser on the private deployment, expected scope/verification status, stable dedicated key configured privately. Record match/reachability booleans only — never the private URI or client/key values. Portal edits need their own approval | operator + coordinator | **PENDING** |
| P-3 | **Byte-limit interpretation resolved before the first Send:** MYO playback cap (100 MB / 60 min per track) tracked separately from the API upload ceiling described as `1Gb` in the cache; decimal vs binary / bit-vs-byte interpretation and applicability recorded with sources. The conservative 100,000,000-byte limit stays for both original and returned track; if unresolved or policy must change, STOP — no boundary-sized upload to find out | operator + coordinator | **PENDING** |
| P-4 | **Operation approval:** operator confirms the exact account/fixture/artwork and each operation in the coordinated run — upload-URL request, signed audio PUT if needed, transcode polls, optional saved cover POST, and one new `POST /content` — upfront, since Send chains them without a pause. No update, delete, retry, alternate payload, or cleanup is implied. If a live contract mismatch would require human review between transcode and create, the run stays blocked unless a verified pre-create fail-closed check exists | operator | **PENDING** |
| P-5 | **Baseline recorded:** no existing delivery row/job for the fixture; account playlist baseline observed in the correct account; serial `yoto` consumer confirmed on the single queue-consuming node; recognizable test label chosen | operator + coordinator | **PENDING** |

### 5.1 Sanitized evidence items

Redaction rules for every item: never record a real account name/email, full callback URL/query, token or encryption key, verifier/state/code, auth header/cookie, signed URL/query, provider upload/card/user IDs, actual media URLs, local paths, private tags/titles, or raw provider payloads/logs/screenshots. Use consistent placeholders, booleans/equality checks, units and status codes. Redact before writing, not afterward. Run record must include: date/time, checked/deployed SHA, deployment class (private), pseudonymous fixture/account labels, permission reference, approved operations, callback preflight result, byte-limit decision, baselines.

| # | Evidence item | What to record (sanitized) | Automated counterpart | Status |
|---|---|---|---|---|
| 1 | **Login** through `/settings/yoto`: consent, clean return to Connected | approved grant names + status booleans; no token bodies | C2/C5 controlled coverage (§2) | **PENDING (operator)** |
| 2 | **Refresh:** wait until the stored access token is naturally expired (or inside the existing 60 s margin); the one approved delivery worker triggers refresh | grant-path success boolean; rotated pair saved before use (allowlisted outcome + non-secret expiry metadata, no token comparison); no reconnect-required flag. Do not force expiry with DB edits, decrypt/copy tokens, start a second worker, or send a second book to force it; if unobserved, record a gap | C4 controlled coverage (§2) | **PENDING (operator)** |
| 3 | **Real transcode response:** envelope/path (`loudnorm=false`), pending/ready behavior, key presence/types for `transcodedSha256`/`transcodedInfo`, non-sensitive format/duration/byte-size/channel values before/after normalization | observed shape with placeholders (no hashes/URLs/raw diagnostics) | D4 controlled coverage (§3) | **PENDING (operator)** |
| 4 | **Minimal playlist payload actually sent:** field names/types incl. null/empty fields — no `cardId`, one chapter one `audio` track, `trackUrl: "yoto:#<redacted>"` matching the transcode hash, optional `metadata.cover.imageL` linked to the saved-cover result; response status; validated association | actual sent shape (not a reconstruction from code); "minimal" means the shipping v0.1 shape that works — do not trim fields and re-create to find out | D5/D6 controlled coverage (§3) | **PENDING (operator)** |
| 5 | **One chapter with one track + audible playback:** operator positively identifies the exact playlist in the correct account, checks structure and retained artwork when applicable, and listens to recognizable audio on an available Yoto app/player | surface + audible result; POST success/visible playlist alone is not listening evidence; unavailable app/player is a recorded gap, not a pass | none — live-only | **PENDING (operator)** |
| 6 | **Stored association after restart:** after terminal settlement, restart SoundShelf with the same DB/storage/key (not a page reload); connected state and fresh DB/UI reads show the same delivered row and title/card association | redacted aliases; equality booleans | C3/D2 component coverage (§2–§3) + G-02 | **PENDING (operator)** |
| 7 | **Unchanged master checksum:** SHA256 of the same owned master before vs after the run; ready/download state unchanged; no import job changes | `before == after` boolean | D9 controlled coverage (§3) | **PENDING (operator)** |
| 8 | **Repeat click makes no second playlist:** reopen the book and attempt repeat only via the normal UI (if Send is gone/disabled, record as blocked, don't bypass); one local delivery identity, no new yoto job/create, and no second matching playlist in the correct account from before/after observations — not inferred from the DB alone | UI state + remote before/after booleans | D2/D7 controlled coverage (§3) | **PENDING (operator)** |

## 6. Divergence and gap log

Format per entry: `ID | case or live check | spec/cache reference + expected | sanitized observed/source (SHA/date) | impact | disposition | owner + next action | approval reference and status`.

### 6.1 Entries from the automated trace (this revision)

| ID | Case/check | Reference + expected | Observed (source) | Impact | Disposition | Owner + next action | Approval |
|---|---|---|---|---|---|---|---|
| G-01 | D9 — import completion enqueues no delivery | `SPEC-yoto-delivery.md` D9: "no import completion automatically enqueues it"; every case requires automated coverage | No import test asserted absence of `yoto` jobs before this trace (traced at `e6b8b70`, 2025-12-18) | Coverage gap in a numbered acceptance case | **Closed** — assertion added to `L/import_worker_test.exs` "publishes a verified master and clears the checked source" at `b31604b` | implementer — done | n/a — test-only change within approved scope |
| G-02 | C3/D2 — restart persistence | C3: pair "survives restart"; D2: "restarts … cannot create competing deliveries" | No automated full-application restart test exists at `b31604b`; persistence is component-tested (row round-trip, vault restart, independent-VM key compatibility, replay inertness) | Restart composition not machine-proven offline | **gap (observation-only remainder)** — real restart with same DB/storage/key is live evidence item 6; no new local restart test added because each link is component-covered and the operator restart is independently required | operator + coordinator — live run | pending |
| G-03 | C3 — production query-log policy | C3: "Production disables the automatic Ecto query log" | `log: false` present in the production branch of `config/runtime.exs` at `b31604b` — verified by inspection, no test asserts the prod config flag; the privacy property itself is automated (ciphertext-only params even with logging on) | Defense-in-depth config flag unasserted | **documentation-only** — fact recorded; the load-bearing property is automated | implementer — recorded | n/a |
| G-04 | C5/D8 — keyboard and viewport behavior | C5: "keyboard-accessible desktop/mobile controls"; D8 trace note | PhoenixTest asserts DOM structure only; keyboard reachability/focus/activation and desktop/mobile rendering are not automated at `b31604b` | Accessibility/usability verification incomplete until reviewed | **gap (observation-only)** — local controlled browser review before the live session; untested viewport/keyboard behavior must be logged in the run record | implementer + operator — pre-live review | pending |
| G-05 | D3 — TLS rejection negative assertion | D3: "TLS checks remain enabled" | Transport tests exercise real TLS with chain+hostname verification succeeding against a pinned local CA (`b31604b`), but no test asserts rejection of an untrusted certificate/hostname | Negative verification behavior unproven by test (positive path proven) | **documentation-only** — marked per plan instruction rather than claimed as full TLS coverage; verification is the platform default, never disabled in application code | implementer — recorded | n/a |
| G-06 | test infrastructure — fresh-worktree storage parent | `backend/README.md`: tests must run per the documented procedure | `backend/tmp` (git-ignored) missing on a fresh worktree made every configured-root test fail with `:staging_failed` (87 failures at `e6b8b70`); storage validator refuses roots whose ancestors do not exist by design | Environment-dependent red gate — exactly what verification must not hide | **Closed** — `test/test_helper.exs` provisions the parent at `b31604b`; recorded in §1.1 | implementer — done | n/a — test-only change |

### 6.2 Open live-run comparison items (contract questions to answer with real-provider evidence)

These are the spec/cache contract uncertainties the live run must resolve. None is answered by automated tests; do not guess permissive answers.

| ID | Question | Reference tension | Status |
|---|---|---|---|
| L-01 | Byte-limit interpretation: decimal vs binary / bit-vs-byte for the MYO playback cap and the API upload ceiling, and which size(s) each applies to | `SPEC-yoto-delivery.md` media policy; cache prose `/1024/1024` display vs `1Gb` upload ceiling; MYO support limits 100 MB/60 min | **PENDING** — pre-flight P-3; stop if unresolved |
| L-02 | Transcode response shape: poll route absent from cached OpenAPI; envelope/fields (`transcodedSha256`, `transcodedInfo`) vs guide | `docs/vendor/yoto/myo/uploading-to-cards.md` vs cached `openapi.json` | **PENDING** — evidence item 3 |
| L-03 | Channel representation on the wire: numeric `1`/`2` in guide examples vs `mono`/`stereo` in schema/reference; client accepts both on input, emits strings on create | `docs/vendor/yoto/myo/how-playlists-work.md` vs `docs/vendor/yoto/reference/card-content-schema.md`; `backend/lib/sound_shelf/yoto/client.ex` | **PENDING** — evidence items 3–4 record actual observed input/output |
| L-04 | Accepted source formats vs transcode output format vs playlist track format enum — only the fixture's actual input is proven on the run; OpenAPI Media prose says MP4/AAC output, not an input list | cached `openapi.json` Media prose; `SPEC-yoto-delivery.md` media policy | **PENDING** — do not generalize from one fixture |
| L-05 | Create field drift: `display`, defaults, `uid`, `overlayLabel`, `metadata.cover.imageL` vs guide/reference/OpenAPI; cover retention in the real playlist | guide/reference/OpenAPI drift; #175 cover slice | **PENDING** — evidence items 4–5 |
| L-06 | Actual `fileSize` units on the wire (bytes assumed) vs display units | cached docs | **PENDING** — evidence item 3 |

### 6.3 Spec-vs-implementation differences found during this trace

None beyond the entries above: the implementation matches both specs' documented assumptions everywhere the trace could verify offline. The conservative reading (channels accepted as `1`/`2`/`mono`/`stereo` on input, emitted as strings on create) is intentional parser behavior already documented in the implementation plan, not a divergence; its live-wire resolution is L-03. No policy change arose; had one arisen, work would have stopped for approval per the implementation gates.

## 7. Operator-run procedure linkage

When the live gate is scheduled: the operator uses this file's §5 checklist, the preflight approvals in §5.0, and — only if a write is uncertain — the tested recovery procedure in `backend/docs/yoto.md` (rehearsed in §4) with positive facts, the original worker verifiably stopped, and separate approval for resulting writes. The test playlist is never deleted without separate approval. If required evidence cannot be collected safely, the live gate stays open and the missing item is recorded here as a gap — not inferred. Spec updates after the run are documentation-only corrections to `SPEC-yoto-connection.md`/`SPEC-yoto-delivery.md` within their owning sections, linked back here; any policy change stops the work for explicit approval.
