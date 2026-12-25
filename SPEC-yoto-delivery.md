# Spec: Deliver prepared audiobooks to Yoto

Module id: `yoto-delivery`.

Status: Approved product scope, separated from connection at the user's request after spec review. The explicit KISS constraint on durable duplicate prevention remains. v0.1 delivery including the #175 cover slice is implemented with green automated coverage traced in [docs/yoto-v0.1-verification.md](docs/yoto-v0.1-verification.md). The v0.1 live gate is closed there under operator-approved amended criteria after successful end-to-end delivery and operator-confirmed playback; §5–§6 record the residual contract and coverage gaps. Do not read this spec as establishing live evidence beyond that record.

## Objective and scope

From a ready audiobook in SoundShelf, explicitly send the book to the connected Yoto account. SoundShelf creates one new Make Your Own (MYO) playlist containing that book, remembers the association, and prevents another click from creating a duplicate.

There is no delivery-progress display. The user sees acceptance, a disabled send control while the request is outstanding, and the final result. Delivery does not depend on keeping the browser open.

This capability depends on `audiobook-backend` for owned ready media and on `yoto-connection` for connection status and trusted credentials. The [capability map](SPEC.md) owns that dependency direction. The [connection spec](SPEC-yoto-connection.md) owns OAuth, encrypted tokens, refresh, the settings page, and its consumer contract; delivery must not reimplement them. Both capabilities remain ordinary modules in one application/domain. The import pipeline, ready-state rules, downloads, and preserved master remain unchanged.

### Agreed release sequence

- **v0.1:** One new playlist per book, with one chapter containing one audio track. Include the title; the available saved cover belongs to the #175 slice, not the first Send slice (#172). Connect one Yoto account and retain the connection across restarts. Store the completed playlist association and prevent duplicate sends. No progress display. (v0.1 originally also limited books to strictly under 60 minutes; that cutoff was SoundShelf's own gate, never a proven provider limit, and #240 removed it — see the eligibility policy below.)
- **Existing-playlist append:** whole-book addition to existing playlists is the separate [Yoto append capability](SPEC-yoto-append.md), independent of the splitting milestones; it is not a playlist editor.
- **v0.5:** Split longer books automatically at detected silence gaps into tracks within Yoto's limits. Leave the master unchanged.
- **v1.0:** Reuse the silence-detection candidates and provide a simple UI to audition five seconds before and after a candidate and choose split points.

The later milestones are roadmap commitments, not implementation-ready requirements. Their unresolved policies appear below.

### Not in v0.1

No existing-playlist selection or editing, playlist deletion, physical-card linking, player control, multiple Yoto accounts, automatic delivery after import, splitting, silence analysis, audition UI, metadata editor, extension changes, or new public delivery API.

## Current system and evidence

Phoenix owns the web interface; Ash owns persistent rules and actions; Postgres owns records; Oban owns durable jobs; local disk owns media. Keep this design: [[docs/system-design.md]].

- The detail page already reads a book and shows its import result and ready download: [[backend/lib/sound_shelf_web/live/audiobook_live/show.ex]].
- `Library.master_download` resolves only a readable, owned ready master. Its path and media type are for trusted server code: [[backend/lib/sound_shelf/library/audiobook/actions/master_download.ex]].
- `Library.cover_read` resolves saved, owned cover bytes without fetching the original cover URL again: [[backend/lib/sound_shelf/library/audiobook/actions/cover_read.ex]].
- Import acceptance already connects an Ash action to transactional Oban insertion: [[backend/lib/sound_shelf/library/audiobook/changes/enqueue_import.ex]]. Reuse the pattern, not the import job or import lifecycle.
- Browser routes retain session and CSRF protections: [[backend/lib/sound_shelf_web/router.ex]].

The read-only Yoto cache documents authorization code with PKCE, rotating single-use refresh tokens, and the `user:content:manage` and `offline_access` scopes. It also documents the upload/transcode/create flow, checksum reuse, and cover upload. See References.

Yoto's [MYO support limits](https://support.yotoplay.com/en_gb/how-much-audio-fits-on-a-make-your-own-card-r1ssdFimfl.md), consulted on 2026-11-06, list 100 MB and 60 minutes per track, plus 100 tracks and 500 MB / five hours per card. The developer API separately describes a 1 GB upload ceiling; that does not establish MYO playback eligibility. The per-track 60-minute line is contradicted as a hard API limit by the owner's first-party website test (#240: a 61-minute book and roughly two-hour books, each under 100 MB, work on Yoto's own website), so SoundShelf no longer treats it as a delivery gate. The per-card totals remain documented MYO guidance that SoundShelf applies on append; they are not proven API rejections either. The exact byte-unit interpretation and provider application of the byte ceiling remain open live-contract gaps.

## v0.1: Deliver an audiobook

**Current behavior:** An eligible ready book's detail page offers explicit Send to Yoto; delivery is never automatic after import. Acceptance disables another send, and the final result survives navigation and restarts. Success shows the associated playlist's title and Yoto `cardId`; the current page shows no external destination link.

### Eligibility and media policy

- Accept only an existing ready book with a readable owned master and a usable connection. The client supplies the audiobook ID, never a path, destination URL, token, or playlist ID.
- Probe the master with the existing FFprobe facilities. Require a positive numeric duration; there is no maximum. Missing, zero, negative, or nonnumeric duration metadata is not eligible. Do not round the displayed duration to decide eligibility. (Before #240, exactly 3,600 seconds and longer were ineligible; that v0.1 cutoff is historical.)
- Use the conservative byte ceiling of 100,000,000 bytes for both the source upload and the Yoto-transcoded track. Unknown or invalid size/duration is not eligible. The first real delivery did not resolve the provider's size interpretation; it remains an open live-contract gap, so this ceiling stays.
- Upload the existing master as-is using its trusted media type. Do not split, normalize, compress, or re-encode it locally for v0.1. Oversized or unsupported files receive a clear refusal rather than a hidden conversion.
- The job resolves the master again through `Library.master_download` before upload and probes the exact stable view it uploads, because the master may have been replaced after acceptance. The returned transcode (step 5 below) remains the final limit check for the transcoded track. Probes and remote calls remain outside database transactions.
- **#175 cover slice:** Upload the saved cover when available; do not refetch the original cover URL. Missing, unreadable, or refused artwork is logged and falls back to an audio-only playlist; it never fails successful audio delivery and stores no warning.
- Bound the derived Yoto playlist title to the documented 140-character maximum without changing SoundShelf's title. Use it for the chapter and track title. No additional metadata editing or icon upload is required.

### Upload and playlist contract

1. Calculate the source file's SHA256 with bounded memory.
2. Request `GET /media/transcode/audio/uploadUrl` with the checksum and safe filename.
3. If `uploadUrl` is present, stream the file to it with PUT and the correct content type. If it is null, use the returned `uploadId` without another upload; this is documented checksum reuse.
4. Poll `GET /media/upload/{uploadId}/transcoded?loudnorm=false` until the transcoded SHA256 and complete media information are available, or a finite deadline is reached. This route appears in the guide, not the cached OpenAPI paths. The guide's only completion criterion is a present `transcodedSha256`: a 200 response without one is not yet complete and stays pending within the deadline, whatever its shape — subject to one affirmative exception: a non-null `error` value at the top level or inside the transcode object fails fast, while a null `error` is no error and stays pending like any other hash-less body. Among non-200 responses, a 404 stays pending rather than rejected, in case the provider creates the transcode record only asynchronously after the upload completes (that creation behavior is unobserved, so the 404 tolerance covers a possibility, not a verified provider behavior); a 429 is retried within the deadline, respecting `Retry-After`; any other 4xx fails fast. Once the hash is present the result is final, so malformed hashes or invalid media values are permanent and fail fast rather than consuming the queue until the deadline.
5. Validate the returned track as positive-duration media within the byte ceiling. Use the returned format, duration, size, and documented channel representation, not assumptions from the source master. The duration itself carries no upper bound.
6. **#175 cover slice:** If a saved cover is available, POST its bytes to `/media/coverImage/user/me/upload?autoconvert=true&coverType=default`. Use the returned media URL as `metadata.cover.imageL`. The first Send slice (#172) created the audio-only playlist without this step.
7. POST `/content` without `cardId`, with one chapter and one `audio` track whose URL is `yoto:#<transcodedSha256>`. No stream track, public SoundShelf audio URL, or physical-card operation is used.
8. Validate the returned `card.cardId` and save the association before reporting success.

Use a dedicated Req client with ordinary TLS certificate and hostname verification. API and token hosts are fixed. Treat signed upload URLs as private provider capabilities: require HTTPS on port 443 with no userinfo, never log them, and never send the Yoto bearer token to them. They arrive from the authenticated API over verified TLS, so no hostname allowlist is needed. Disable redirects and automatic retry of playlist creation and token exchange/refresh. Do not alter the HLS or supplied-cover fetch policies.

The finite execution bounds are 30 seconds for API/token requests, 10 minutes for an audio PUT, and 30 minutes total for transcode polling. Poll with bounded backoff, respecting `Retry-After`, rather than the guide's tight half-second loop.

### Durable association and duplicate prevention

Use a separate Ash-backed delivery resource, not new import states on `Audiobook`. Store the audiobook ID, status, any safe failure code, and the returned playlist ID/title. Tokens, signed URLs, local absolute paths, checksums, and raw provider responses are not delivery attributes.

For v0.1, a database uniqueness constraint permits only one delivery identity per audiobook. Retrying a known-safe failure reuses it. A successful association prevents another send even after refresh or restart. This narrow v0.1 constraint may change through a forward migration when delivery to existing playlists is specified; do not build a destination registry now.

Acceptance refuses when the connection status is missing or reconnect-required, then creates the row and inserts one Oban job in the same short transaction through Ash actions, using the existing transaction-hook pattern. Job arguments contain only the delivery ID. Use a separate `yoto` queue with one consumer on the single queue-consuming application node; slow delivery must not occupy the imports queue. Persistent transition guards, not the disabled button or Oban uniqueness alone, enforce duplicate prevention.

Keep duplicate prevention to one unique delivery row per book, its nullable playlist ID, and one status field: `pending`, `creating`, `delivered`, `failed`, or `unknown`. These are correctness data, not a user-facing progress model. An atomic `pending -> creating` update is the create-dispatch guard; only the worker whose update succeeds may POST `/content`. Do not add a separate guard field, lock table, attempt ledger, lease, fencing-token system, or generalized idempotency layer.

- Use one Oban attempt per accepted send in v0.1. Before playlist creation could have been sent, ordinary failures become `failed`; an explicit safe retry changes the same row back to `pending` and inserts one job transactionally, only when its previous job is no longer active. Refresh failures that need a new login stop and ask for reconnection.
- After a documented, definite create rejection, report failure; permit retry only when it is known no playlist was created.
- If creation may have reached Yoto but the reply or local association write is lost, retain `creating` or record `unknown` and keep the send blocked. A restarted or replayed job must not issue another create request. This includes a crash after the status transition but before the request; safety takes precedence over automatic recovery.
- Without a documented provider idempotency guarantee, do not promise exactly-once delivery. Document a short operator procedure to check the Yoto app and either attach the confirmed playlist ID or authorize retry after confirming no playlist exists and the original worker has stopped. Abrupt crashes may also require operator handling of a stranded `pending` row. No automatic reconciliation, title matching, sweeper, or new recovery UI.

### User-facing behavior

Show only connection/eligibility notices, acceptance, final failure or unknown outcome, and the completed playlist association. While outstanding, disable Send to Yoto without percentages, elapsed time, stage labels, or a delivery activity screen. Refresh/reopen must rebuild the same control state from persisted data.

Use an ID-only notification and a fresh domain read to show a terminal result on an open detail page. A reopened page reads the result even if the notification was missed. No progress-polling subsystem is required.

Delivery failures never call import retry, change audiobook readiness, remove a master, or hide its download. Linking the finished playlist to a physical MYO card remains in Yoto's own app.

## Later milestones: open questions only

Nothing below is built in v0.1. Each milestone gets its own spec when it starts; these are the questions that spec must answer.

- **v0.5 silence splitting:** chunk length, silence thresholds, fallback when no gap fits, short trailing chunks, chapters versus tracks, and books over the whole-card limit (no silent multi-playlist delivery). Temporary per-destination files only; the master is preserved and every interval appears once, in order.
- **v1.0 split review:** how candidates are presented and persisted, and whether five-second previews play the master or temporary snippets. Reuse the v0.5 candidates; no second detector or waveform editor.

## v0.1 acceptance cases

Every numbered case requires automated coverage; real-provider checks supplement it. Connection cases C1-C5 belong to the provider spec rather than being duplicated here.

1. **D1 - Eligibility:** A ready, owned, supported master of any positive duration within the byte ceiling can be accepted, including books of exactly one hour and longer. Processing, failed, missing, unreadable, malformed, oversized, and unknown-duration books cannot be delivered. The worker rechecks the file before upload. (Before #240, exactly-3,600-second and longer books were also refused.)
2. **D2 - Durable acceptance:** The delivery row and its job commit together or neither commits; a missing or reconnect-required connection refuses acceptance. Double clicks, concurrent tabs, direct repeated action calls, restarts, and replayed jobs cannot create competing deliveries. Browser closure does not stop the accepted job.
3. **D3 - Media upload:** The client streams the correct owned file with its checksum and media type. Null upload URLs reuse the returned upload ID without PUT. No local conversion occurs, TLS checks remain enabled, and bearer credentials are never forwarded to the signed upload host.
4. **D4 - Transcoding:** Pending, ready, rejected, malformed, rate-limited, and timed-out results are handled within finite bounds. `loudnorm=false` is supplied. Invalid or byte-over-limit returned media information prevents playlist creation; over-hour returned durations are ordinary valid media.
5. **D5 - Playlist creation:** Create sends no `cardId`, contains exactly one chapter and one audio track, uses the transcoded reference and metadata, and saves the returned playlist association. Long titles receive a valid bounded destination title without changing library metadata.
6. **D6 - Cover (#175):** An available saved cover is uploaded and referenced. Absent, unreadable, or refused cover yields a usable audio-only playlist, without refetching the original URL or retrying successful audio. This case was not part of the first Send slice (#172).
7. **D7 - Duplicate safety:** An active or delivered identity cannot be sent again. A safe pre-create failure can retry using the same identity. A timeout, crash, or local write failure across the create boundary blocks blind retry; a replayed worker never clears the dispatch guard or creates another playlist.
8. **D8 - Detail page:** Acceptance disables Send to Yoto, success shows the stored association, and failure/unknown results show bounded actionable text. Navigation and reload restore the persisted behavior. No percentage, stage, elapsed-time display, or progress screen appears.
9. **D9 - Isolation:** Every delivery outcome leaves the audiobook's metadata, ready state, master bytes, download, and import execution unchanged. Delivery uses its own queue, and no import completion automatically enqueues it.

## Implementation conventions

Extend the existing application; do not regenerate it. Technical HTTP and media operations return results; Ash actions own delivery acceptance, transition guards, associations, and retry eligibility. Controllers, LiveViews, and workers do not own a parallel business workflow. Credential writes belong to `yoto-connection`.

Project structure:

- `backend/lib/sound_shelf/yoto.ex` and `backend/lib/sound_shelf/yoto/`: shared Yoto domain, delivery resource/actions/worker and narrow technical client.
- `backend/lib/sound_shelf_web/live/audiobook_live/show.ex`: Send and final-result controls; connection settings are owned by the provider spec.
- `backend/test/sound_shelf/yoto/` and `backend/test/sound_shelf_web/live/audiobook_live/`: action/worker/media and PhoenixTest coverage.
- `backend/config/config.exs`, `backend/priv/repo/migrations/`, and `backend/priv/resource_snapshots/`: queue configuration and generated persistence artifacts.
- `backend/docs/yoto.md`, `backend/README.md`, and `docs/yoto-v0.1-verification.md`: operations, configuration references, and sanitized runtime evidence.

### Code style

Use the existing action-interface style, for example the current trusted ready-master read:

```elixir
Library.master_download(audiobook_id,
  private_arguments: StorageRoot.private_arguments(conn)
)
```

This illustrates existing style, not a proposed web-to-worker argument contract. Production workers use server-owned configuration, never storage parameters from a request.

Use normal Ash create/update actions for persisted changes, short transactions, `after_action` hooks for transactional enqueue, UUIDv7 resource IDs, forward migrations and resource snapshots, top-level aliases/imports, and the existing formatter and quality gates. Do not add `authorize?: false`. Consult the Ash and Phoenix project skills when implementing.

### Testing strategy and commands

Use `backend/test/sound_shelf/yoto/` for delivery actions, persistence, and workers and `backend/test/sound_shelf_web/live/audiobook_live/` for its PhoenixTest coverage. OAuth/settings tests belong to the connection spec. Use ExUnit/Postgres, Oban test helpers, isolated temporary storage, real short audio fixtures, and a controlled HTTP test boundary.

Run these commands from `backend/` during implementation. Focused test paths are implementation targets; use them after the corresponding files exist:

```sh
mix phx.server
mix test test/sound_shelf/yoto
mix test test/sound_shelf_web/live/audiobook_live/show_test.exs
mix compile --warnings-as-errors
mix assets.build
mix ci
```

Media prerequisites are `ffmpeg -version` and `ffprobe -version`. Record sanitized real-provider evidence for login, refresh, a short delivery, the correct playlist structure, saved association after restart, repeat-click prevention, unchanged master checksum, and audible playback. Verify desktop and mobile browser controls. Actual playback/card linking may require the operator's Yoto app or player; report that gap if unavailable.

Mocks and a successful POST alone do not establish listening-ready delivery. Do not claim implementation checks passed while only drafting this spec.

## Boundaries and approval

**Always:** Preserve the master and import lifecycle; validate through Ash; retain Phoenix protections and the private LAN/Tailscale access boundary; use ordinary verified HTTPS for Yoto; minimize retained provider data; keep vendor docs read-only; report verification gaps.

**Approved scope:** One delivery resource and its forward migration/snapshot, a serial delivery queue, and minimal detail-page controls, consuming the separately specified connection capability. Approval does not authorize unrelated dependencies, a general settings system, or other roadmap milestones.

**Ask first:** Change delivery limits, add dependencies, weaken TLS or destination policies, build existing-playlist management/splitting, add account switching, change deployment exposure, or add automated reconciliation. Obtain explicit confirmation for each real remote upload/create/update operation; approving the spec is not blanket permission to modify the Yoto account.

**Never:** Commit credentials/private signed URLs, log provider secrets or callback codes, accept a client path, automatically deliver imported books, overwrite an existing playlist in v0.1, blindly retry uncertain creation, modify the master, or weaken existing checks.

### Implementation status and remaining gates

End-to-end v0.1 delivery succeeded on the real test account and the operator confirmed playback; the live gate closed under the amended criteria. Sections 5–6 of [the verification record](docs/yoto-v0.1-verification.md) are the authority for what remains unresolved, including the MYO byte-limit interpretation, exact transcode response shape, channel representation, file-size units, actual create payload and field/cover identity, natural-expiry refresh, independently authenticated pre-delivery remote baseline, import-job invariance, and keyboard/viewport observation. Section 7 links the operator-run procedure. Do not guess permissive answers from the cache's schema, examples, and upload guide where they disagree.

Real remote writes still require separate permission; v0.1 remains create-only. The [v0.1 verification record](docs/yoto-v0.1-verification.md) links the completed evidence and residual gaps, and [backend/docs/yoto.md](backend/docs/yoto.md) is the current operations document.

## References

- [[SPEC.md]] and [[docs/system-design.md]]: current scope, boundaries, and architecture.
- [[SPEC-yoto-connection.md]]: provider-owned connection/credential contract.
- [[backend/AGENTS.md]] and [[backend/README.md]]: implementation rules and checks.
- [[docs/vendor/yoto/authentication/browser-auth.md]] and [[docs/vendor/yoto/authentication/headless-cli-auth.md]]: PKCE and rotating refresh tokens.
- [[docs/vendor/yoto/authentication/scopes.md]]: permission scope definitions.
- [[docs/vendor/yoto/myo/uploading-to-cards.md]]: upload, transcode, and create sequence.
- [[docs/vendor/yoto/myo/how-playlists-work.md]] and [[docs/vendor/yoto/reference/card-content-schema.md]]: chapter/track structure.
- [[docs/vendor/yoto/myo/uploading-cover-images.md]]: saved-cover upload.
- [[docs/vendor/yoto/openapi.json]]: inspect specific operations with `jq`, not the entire file.
- [[docs/vendor/yoto/get-started/data-privacy.md]] and [[docs/vendor/yoto/reference/terms-and-conditions.md]]: credential, privacy, content-rights, and service restrictions.
