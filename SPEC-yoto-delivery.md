# Spec: Yoto delivery v0.1

- Module id: `yoto-delivery`
- Status: Approved product contract; the explicit KISS constraint on durable duplicate prevention remains. v0.1 delivery including the #175 cover slice is implemented with green automated coverage and delivered once live on the authorized test account. The live gate closed under operator-approved amended criteria after successful end-to-end delivery and operator-confirmed playback; §5–§6 of [docs/yoto-v0.1-verification.md](docs/yoto-v0.1-verification.md) retain the residual contract and coverage gaps, and this spec does not establish live evidence beyond that record.
- Depends on: `audiobook-backend`, `web-library`, `yoto-connection`
- Consumed by: no other product capability
- Initiative: [SPEC.md](SPEC.md)

## Objective

Let the SoundShelf user send one eligible finished audiobook to the installation's connected Yoto account as one new playlist containing one chapter with one audio track. Delivery is durable, serial, duplicate-safe, and explicitly user-initiated. It does not change the library item, master, import state, metadata, or storage contract.

This spec authorizes only the v0.1 operation shape described here, and only after the separate operator authorization required by the initiative. It does not authorize deletion, updates, automatic sync, chapter-aware splitting, multiple destination accounts, playlist editing, physical-card linking, player control, a new public delivery API, or appending to an existing playlist. Existing-playlist append is the separate capability in [SPEC-yoto-append.md](SPEC-yoto-append.md).

## Product contract

### Eligibility and acceptance

- Explicit **Send to Yoto** on the audiobook detail page is the only delivery trigger. Import completion never enqueues delivery.
- The input is one audiobook ID. Callers never supply paths, filenames, roots, checksums, provider IDs, titles, or credentials.
- The book must exist, be ready, and have an owned, safe, positive-size master. Unsafe ownership, symlinks, missing/unreadable files, empty files, unknown size, or failed probes are refused.
- Size must be no more than exactly 100,000,000 bytes; duration must be a positive numeric value, at any length — there is no maximum. Missing, zero, negative, or nonnumeric duration metadata is not eligible. No rounding accepts a boundary violation. [`MediaLimits.source_duration/1`](backend/lib/sound_shelf/yoto/media_limits.ex) is the one policy shared by acceptance and the worker's exact stable-view recheck. (Before #240, exactly 3,600 seconds and longer were ineligible; that v0.1 cutoff was SoundShelf's own gate, never a proven provider limit.)
- Use the conservative byte ceiling of 100,000,000 bytes for both the source upload and the Yoto-transcoded track; unknown or invalid size/duration is not eligible. The first real delivery did not resolve the provider's size interpretation; it remains an open live-contract gap, so this ceiling stays.
- The connection must exist and not be reconnect-required. Missing or reconnection-required connection refuses acceptance before a row/job commits. Configuration/vault unavailability is a bounded unavailable outcome.
- One durable `yoto_deliveries` row per audiobook is the delivery identity. Acceptance and the ID-only Oban insertion commit together or neither. Double clicks, concurrent tabs, repeated action calls, stale browser events, restarts, and replayed jobs cannot create competing delivery identities.

### Delivery lifecycle

The row stores only durable state: audiobook identity, status, one bounded safe failure code, and the validated playlist association. It does not store credentials, signed URLs, local paths, checksums, upload IDs, raw provider responses, or a job ledger. Statuses are exactly `pending`, `creating`, `delivered`, `failed`, and `unknown`:

- `pending`: accepted and waiting for, or owned by, a queued job.
- `creating`: the atomic `pending → creating` transition has claimed the single playlist-create dispatch.
- `delivered`: the returned playlist association was validated and committed.
- `failed`: a terminal pre-create failure with one bounded safe failure code.
- `unknown`: the outcome crossed the remote-create boundary or a local association write could not be confirmed; never retry blindly.

Ordinary retry is permitted only from `failed`. It rechecks master eligibility and connection state, keeps the same row identity, and transactionally enqueues one replacement job. Terminal job history is not required for ordinary retry; an old active job still blocks it. `creating` and `unknown` are blocked from ordinary send/retry even when no active job remains.

[`DeliveryWorker`](backend/lib/sound_shelf/yoto/delivery_worker.ex) is a thin Oban shell on the serial `yoto` queue with `max_attempts: 1`, a 45-minute worker timeout, and exactly `%{"delivery_id" => id}` as arguments. [`DeliveryOrchestrator`](backend/lib/sound_shelf/yoto/delivery_orchestrator.ex) owns the flow outside database transactions. Replaying a non-pending row is inert; only one caller can win the create claim. Oban/Lifeline announcements are invalidation hints carrying only IDs; readers reread persisted state.

Delivery has no sweeper or automatic state repair. A crash or discard before the worker-owned failure/settlement write can leave a `pending` row whose job is gone, especially before the create claim. That row is not proof of safe replay or provider absence; the page has no separate stranded-pending presentation, ordinary retry refuses it because it is not `failed`, and the two recovery actions do not apply to `pending`. The approved operator posture is to inspect and leave the book blocked rather than reset or replay it by hand. This is a deliberate residual operational limitation, not an exactly-once or self-healing claim.

### Media upload pipeline

The delivery and append flows share [`MediaUpload`](backend/lib/sound_shelf/yoto/media_upload.ex):

1. Resolve the owned ready master through Library's server-owned `master_download` read.
2. Acquire Storage's private stable-view hard link. The size check, source probe, SHA256 checksum, and PUT all read that one version. This prevents hashing one master version and uploading another when chapter replacement happens concurrently. The stable view is internal and never exposed.
3. Recheck size and duration on the stable view; acceptance-time facts are not proof about the exact version being uploaded.
4. Hash exactly the stable bytes as lowercase hexadecimal SHA256 with bounded-memory streaming.
5. Fetch the current usable token through [`AccessToken.fetch/0`](backend/lib/sound_shelf/yoto/access_token.ex); do not pin or persist it.
6. Request an upload URL with the checksum and safe filename. A null upload URL is checksum reuse and reuses the upload ID without a PUT.
7. If a signed upload URL is returned, validate it before opening the master: HTTPS, nonempty host, no userinfo, no fragment, port absent or 443, bounded length. Do not follow redirects. Stream the exact original bytes with the trusted media type/content length and **no bearer token** to the signed host. Never convert or write the master.
8. Poll the transcode with `loudnorm=false` until a present `transcodedSha256` completes the result or the finite 30-minute deadline is exhausted. Responses without the hash stay pending, including unrecognized pending shapes and a 404 while the provider creates the record. A non-null top-level or transcode-level `error` fails fast; a null error does not. 429, 5xx, and transport failure stay inside the bounded retry loop; other 4xx responses are rejected. Once the hash is present, validate positive numeric duration at any length, integer file size in `1..100,000,000`, channels `mono`/`stereo` (accepting numeric `1`/`2` and mapping them to strings), and format. A format must be one of the supported values; the implementation also accepts and preserves a present empty string as a response-shape accommodation whose live meaning remains unverified, not as proof that blank format is provider-valid. Malformed ready values fail fast rather than occupying the serial queue.
9. Use bounded backoff (1 second initial, doubling to a 15-second cap), honor valid integer/date Retry-After values within the deadline, and never accept a result after the deadline. API requests have a 30-second bounded timeout; token exchange/refresh uses a 15-second connect bound plus a 30-second receive bound; an audio PUT has a 10-minute timeout. This poll is the only provider retry loop; upload-url, PUT, and playlist-create are single-shot. All provider requests use verified HTTPS to fixed provider hosts with redirects disabled.

The byte-limit interpretation in the provider documentation remains unresolved; the first real delivery did not resolve the provider's size interpretation, so the implementation keeps the conservative 100,000,000-byte limit. Do not infer decimal/binary or bit/byte meaning from the one small live fixture.

### Playlist creation and cover enrichment

After successful transcoding, the delivery flow bounds the library title to at most 140 code points without splitting grapheme clusters; the library title itself is unchanged. It then creates exactly one new playlist with no `cardId`, one chapter, and one `audio` track:

- `trackUrl` is `yoto:#` plus the validated transcoded hash;
- the returned duration, file size, format, and channels are copied into the chapter/track/media metadata;
- the title is the bounded audiobook title;
- the create response's `cardId` must validate before it is stored.

The exact controlled shape is asserted in tests, but the actual wire payload of the live successful delivery was never captured. Do not claim live confirmation of every field. See [docs/yoto-v0.1-verification.md](docs/yoto-v0.1-verification.md#62-open-live-run-comparison-items-contract-questions-to-answer-with-real-provider-evidence).

If the book has an owned saved cover, the worker uploads those saved bytes once to the fixed cover endpoint with `autoconvert=true&coverType=default`, using the backend-allowlisted saved media type and bearer authentication. The returned media URL is validated and becomes `metadata.cover.imageL` on the same single playlist create. The original cover URL is never fetched here. An absent, unreadable, disallowed, malformed, or refused cover degrades to an audio-only delivery with one bounded log warning: it does not fail delivery, consume an audio retry, create a stored failure/warning, or alter the library's cover state.

Every create outcome without a validated success response — including 4xx, 5xx, redirect, timeout, transport failure, malformed success body, or invalid returned card ID — is ambiguous and never retried automatically. The worker marks `unknown` when its guarded update commits; otherwise `creating` remains. Neither state may be retried blindly. A valid create followed by a failed local association update is also uncertain. Completion stores only the validated card ID and bounded playlist title.

### Operator recovery

The two recovery actions are operator-only documented procedures, not ordinary UI controls:

- `attach_confirmed_playlist`: from `creating`/`unknown`, after positive confirmation that the playlist exists, write the exact confirmed association without a provider call or job. It refuses active jobs, existing associations, stale rows, and races.
- `retry_after_confirmed_absence`: from `creating`/`unknown`, only with explicit `confirm_no_playlist: true`, validate the same master/connection rules and commit one replacement job on the same row. It refuses active jobs and inconclusive observations.

The tested procedure is in [backend/docs/yoto.md#operations-runbook-174](backend/docs/yoto.md#operations-runbook-174). It requires positive facts, a verifiably terminal original worker, and separate operator approval for resulting writes. Never edit provider state, job rows, or delivery rows by hand outside these actions.

### Detail-page presentation

The panel is fixed and bounded, with exactly one presentation at a time:

- no row or eligible input: Send control;
- `pending`, or `creating` with active queue ownership: accepted/in-flight presentation with no progress stages;
- failed: fixed bounded reason plus Retry only when the domain read permits it;
- `creating` with observably gone job or `unknown`: uncertain explanation with no Send/Retry control;
- delivered: escaped stored playlist association and no Send/Retry control.

Send/Retry controls disable while a click is in flight. Acceptance rechecks current master/connection state. Reopen/reload rebuilds from the database, and broadcasts for another audiobook cannot change this page. There is no percentage, elapsed-time display, stage progression, or separate progress screen. Keyboard-accessible desktop/mobile behavior is required by the product contract but remains an open observation-only verification gap.

## Acceptance cases

The IDs are stable acceptance gates. Automated coverage is traced in [docs/yoto-v0.1-verification.md](docs/yoto-v0.1-verification.md#3-coverage-trace--delivery-cases-d1d9). A controlled pass is not a live-provider claim.

1. **D1 — Eligibility:** Ready owned supported masters of any positive duration within the exact byte-size boundary are accepted, including books of exactly one hour and longer; processing/failed/missing books, unsafe/unavailable/foreign-owned/symlinked/empty masters, corrupt/unsupported media, unknown/nonpositive durations, and oversized files are refused. The worker rechecks the exact stable version before upload. (Before #240, exactly-3,600-second and longer books were refused.)
2. **D2 — Durable acceptance:** Record and ID-only job commit together; missing/reconnect-required connection refuses acceptance; double clicks, concurrent tabs, repeated action calls, browser closure, restarts, and replayed jobs cannot duplicate or compete with the one delivery identity. No credentials are pinned.
3. **D3 — Media upload:** Upload-URL requests carry the exact stable-view SHA256 and safe filename; PUT streams exact bytes with type/length and no bearer to validated signed HTTPS destinations; checksum reuse skips PUT; TLS checks remain enabled; no local conversion occurs.
4. **D4 — Transcoding:** `loudnorm=false` is supplied; incomplete responses remain inside the bounded poll; ready values are validated; malformed/rejected/over-limit results fail closed; deadline expiry is terminal before create.
5. **D5 — Playlist creation:** Exactly one create without `cardId` creates one chapter with one `audio` track and the validated transcode media facts. Returned card IDs are validated before being stored. Malformed/ambiguous create outcomes are never retried automatically. Titles are bounded without changing library metadata.
6. **D6 — Cover:** A saved owned cover is uploaded once as bytes and enriches the same create. The original URL is never refetched. Cover absence/failure degrades to audio-only success without stored failure or audio retry. This cover enrichment was not part of the first Send slice (#172).
7. **D7 — Duplicate safety and recovery:** Active/delivered identity cannot resend; failed rows retry only through the same row; create-boundary ambiguity blocks blind retry. The two controlled-provider recovery rehearsals pass. Attach and confirmed-absence retry cannot race into duplicate outcomes. A pre-settlement crash can strand a pending row without automatic repair; that limitation is documented rather than silently replayed.
8. **D8 — Detail page:** Acceptance disables duplicate sends; persisted state is rebuilt after reopen; fixed states and failure copy are bounded; no progress UI exists. Keyboard/viewport behavior remains observation-only in the verification record.
9. **D9 — Isolation:** Delivery outcomes leave library/master/download/import unchanged. Delivery uses its own serial queue. No import completion automatically enqueues delivery.

## Verification status

The controlling record is [docs/yoto-v0.1-verification.md](docs/yoto-v0.1-verification.md). Its automated gate closed at the cited traced revision except the recorded inspection/observation items. The operator-approved live run delivered end-to-end on 2026-12-19, with operator-confirmed audible playback, restart persistence, UI-blocked repeat, and unchanged master checksum. The live gate was closed only under amended v0.1 criteria. The same record keeps these gaps open: live-wire transcode response/create payload, natural-expiry refresh, exact one-chapter structure and cover identity, independently authenticated pre-delivery remote baseline, import-job invariance in the live run, keyboard/viewport observation, byte-limit interpretation, channel representation, and generalization beyond the one MP3 fixture. Do not erase those gaps when summarizing the feature as implemented.

Sections 5–6 of [the verification record](docs/yoto-v0.1-verification.md) are the authority for what remains unresolved, and section 7 links the operator-run procedure. Real remote writes still require separate permission; v0.1 remains create-only.

## Boundaries

- **Always:** Follow [initiative boundaries](SPEC.md#boundaries), preserve duplicate/uncertainty guards, stream the owned stable master unchanged, keep provider operations server-side, use fixed bounded UI copy, and record real-provider gaps honestly.
- **Ask first:** Add/update/delete provider operations, automatic sync, chapter splitting, multiple tracks/chapters, new accounts, changed media limits, background reconciliation, cleanup of remote playlists, or any new UI workflow.
- **Never:** Retry a possibly ambiguous create, put credentials or signed URLs in jobs/logs/errors, follow signed-url redirects, expose paths, modify the master for delivery, treat cover failure as audio failure, or infer verified contract details from indirect provider acceptance.
