# Spec: Deliver prepared audiobooks to Yoto

Module id: `yoto-delivery`.

Status: Approved product scope, separated from connection at the user's request after spec review. The explicit KISS constraint on durable duplicate prevention remains. Implementation has not started.

## Objective and scope

From a ready audiobook in SoundShelf, explicitly send the book to the connected Yoto account. SoundShelf creates one new Make Your Own (MYO) playlist containing that book, remembers the association, and prevents another click from creating a duplicate.

There is no delivery-progress display. The user sees acceptance, a disabled send control while the request is outstanding, and the final result. Delivery does not depend on keeping the browser open.

This capability depends on `audiobook-backend` for owned ready media and on `yoto-connection` for connection admission and trusted credentials. The [capability map](SPEC.md) owns that dependency direction. The [connection spec](SPEC-yoto-connection.md) owns OAuth, encrypted tokens, refresh, the settings page, and its consumer contract; delivery must not reimplement them. Both capabilities remain ordinary modules in one application/domain. The import pipeline, ready-state rules, downloads, and preserved master remain unchanged.

### Agreed release sequence

- **v0.1:** Only books strictly shorter than 60 minutes. One new playlist per book, with one chapter containing one audio track. Include the title and available saved cover. Connect one Yoto account and retain the connection across restarts. Store the completed playlist association and prevent duplicate sends. No progress display.
- **Next delivery extension:** Add books to existing playlists. This comes soon after v0.1 and is independent of the splitting milestones; it is not permission to build a playlist editor now.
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

Yoto's [MYO support limits](https://support.yotoplay.com/en_gb/how-much-audio-fits-on-a-make-your-own-card-r1ssdFimfl.md), consulted on 2026-11-06, list 100 MB and 60 minutes per track, plus 100 tracks and 500 MB / five hours per card. The developer API separately describes a 1 GB upload ceiling; that does not establish MYO playback eligibility. Treat the stricter MYO limits as the delivery policy and verify their application before implementation.

## v0.1: Deliver a short audiobook

**Today:** A ready book can be downloaded but not delivered to Yoto.

**Proposed:** Its detail page offers Send to Yoto. Acceptance disables another send, and the final result survives navigation and restarts. Success shows the associated playlist's title and Yoto `cardId`; add an external link only if its supported destination has been verified.

### Eligibility and media policy

- Accept only an existing ready book with a readable owned master and a usable connection. The client supplies the audiobook ID, never a path, destination URL, token, or playlist ID.
- Probe the master with the existing FFprobe facilities. Require a finite positive duration strictly less than 3,600 seconds; exactly 3,600 seconds is ineligible in v0.1. Do not round the displayed duration to decide eligibility.
- Use a conservative proposed byte ceiling of 100,000,000 bytes for both the source upload and the Yoto-transcoded track. Unknown or invalid size/duration is not eligible. Confirm the provider's size interpretation during the first real delivery.
- Upload the existing master as-is using its trusted media type. Do not split, normalize, compress, or re-encode it locally for v0.1. Oversized or unsupported files receive a clear refusal rather than a hidden conversion.
- Recheck ownership, readiness, duration, and size when the job executes. Long-running probes and remote calls remain outside database transactions.
- Upload the saved cover when available; do not refetch the original cover URL. Missing, unreadable, or refused artwork falls back to an audio-only playlist with a bounded warning and does not fail successful audio delivery.
- Bound the derived Yoto playlist title to the documented 140-character maximum without changing SoundShelf's title. Use it for the chapter and track title. No additional metadata editing or icon upload is required.

### Upload and playlist contract

1. Calculate the source file's SHA256 with bounded memory.
2. Request `GET /media/transcode/audio/uploadUrl` with the checksum and safe filename.
3. If `uploadUrl` is present, stream the file to it with PUT and the correct content type. If it is null, use the returned `uploadId` without another upload; this is documented checksum reuse.
4. Poll `GET /media/upload/{uploadId}/transcoded?loudnorm=false` until the transcoded SHA256 and complete media information are available, or a finite deadline is reached. This route appears in the guide, not the cached OpenAPI paths.
5. Validate the returned track duration and byte size against the delivery limits. Use the returned format, duration, size, and documented channel representation, not assumptions from the source master.
6. If a saved cover is available, POST its bytes to `/media/coverImage/user/me/upload?autoconvert=true&coverType=default`. Use the returned media URL as `metadata.cover.imageL`.
7. POST `/content` without `cardId`, with one chapter and one `audio` track whose URL is `yoto:#<transcodedSha256>`. No stream track, public SoundShelf audio URL, or physical-card operation is used.
8. Validate the returned `card.cardId` and save the association before reporting success.

Use a dedicated Req client with ordinary TLS certificate and hostname verification. API and token hosts are fixed. Treat signed upload URLs as private provider capabilities: require HTTPS, no userinfo, and the approved destination policy; never send the Yoto bearer token to that URL. Disable redirects and automatic retry of playlist creation and token exchange/refresh. Do not alter the HLS or supplied-cover fetch policies.

Proposed finite execution bounds are 30 seconds for API/token requests, 10 minutes for an audio PUT, and 30 minutes total for transcode polling. Respect `Retry-After`, use bounded backoff, and do not run the guide's tight half-second polling loop indefinitely. Exact timeout and upload-host policy verification belongs in the implementation plan.

### Durable association and duplicate prevention

Use a separate Ash-backed delivery resource, not new import states on `Audiobook`. Store the audiobook ID, connection reference, source checksum, delivery outcome, any safe failure/warning code, returned playlist ID/title, and the durable playlist-create dispatch guard. Tokens, signed URLs, local absolute paths, and raw provider responses are not delivery attributes.

For v0.1, a database uniqueness constraint permits only one delivery identity per audiobook. Retrying a known-safe failure reuses it. A successful association prevents another send even after refresh or restart. This narrow v0.1 constraint may change through a forward migration when delivery to existing playlists is specified; do not build a destination registry now.

Acceptance pins the connection through the provider's admission contract and inserts one Oban job in the same short transaction through Ash actions, using the existing transaction-hook pattern. Job arguments contain only the delivery ID. Use a separate `yoto` queue with one consumer on the single queue-consuming application node; slow delivery must not occupy the imports queue. Persistent transition guards, not the disabled button or Oban uniqueness alone, enforce duplicate prevention.

Keep duplicate prevention to one unique delivery row per book, its nullable playlist ID, and one status field: `pending`, `creating`, `delivered`, `failed`, or `unknown`. These are correctness data, not a user-facing progress model. An atomic `pending -> creating` update is the create-dispatch guard; only the worker whose update succeeds may POST `/content`. Do not add a separate guard field, lock table, attempt ledger, lease, fencing-token system, or generalized idempotency layer.

- Use one Oban attempt per accepted send in v0.1. Before playlist creation could have been sent, ordinary failures become `failed`; an explicit safe retry changes the same row back to `pending` and inserts one job transactionally, only when its previous job is no longer active. Refresh failures that need a new login stop and ask for reconnection.
- After a documented, definite create rejection, report failure; permit retry only when it is known no playlist was created.
- If creation may have reached Yoto but the reply or local association write is lost, retain `creating` or record `unknown` and keep the send blocked. A restarted or replayed job must not issue another create request. This includes a crash after the status transition but before the request; safety takes precedence over automatic recovery.
- Without a documented provider idempotency guarantee, do not promise exactly-once delivery. Document a short operator procedure to check the Yoto app and either attach the confirmed playlist ID or authorize retry after confirming no playlist exists and the original worker has stopped. Abrupt crashes may also require operator handling of a stranded `pending` row. No automatic reconciliation, title matching, sweeper, or new recovery UI.

### User-facing behavior

Show only connection/eligibility notices, acceptance, final failure or unknown outcome, an optional cover warning, and the completed playlist association. While outstanding, disable Send to Yoto without percentages, elapsed time, stage labels, or a delivery activity screen. Refresh/reopen must rebuild the same control state from persisted data.

Use an ID-only notification and a fresh domain read to show a terminal result on an open detail page. A reopened page reads the result even if the notification was missed. No progress-polling subsystem is required.

Delivery failures never call import retry, change audiobook readiness, remove a master, or hide its download. Linking the finished playlist to a physical MYO card remains in Yoto's own app.

```changes

```

## Later milestones

### Add to an existing playlist

**Today after v0.1:** Each delivered book owns a new playlist association.

**Proposed:** Select an existing editable MYO playlist and append a book without losing its current chapters, tracks, metadata, or order. Use `/content/mine` to list candidates and `/content/{cardId}` to fetch full content; list responses omit chapters. Updating uses POST `/content` with `cardId`.

Before specifying this extension, decide navigation structure, duplicate-book behavior, whether a book can have multiple destination associations, and how to handle edits made in the Yoto app between reading and saving. The docs inspected do not establish a conditional-update mechanism. Check total playlist size, duration, and track limits before appending. Do not implement update as a destructive replacement built only from the newly added book.

```changes

```

### v0.5: Automatic silence-based splitting

**Today after v0.1:** Books of 60 minutes or longer cannot be delivered.

**Proposed:** Detect silence gaps in the existing master and automatically choose boundaries that produce valid Yoto tracks. Generate only destination-specific temporary files; preserve the master. Every audio interval must appear once, in order, without dropped or duplicated speech.

Before specifying this release, decide the desired chunk length, silence thresholds, search window near the runtime limit, fallback when no suitable gap exists, treatment of shorter trailing chunks, and chapter-versus-track navigation. Measure candidate boundaries and rendered durations rather than assuming stream-copy cuts are exact.

Also decide how books exceeding Yoto's total playlist/card limits are handled; splitting tracks alone does not solve that limit. Do not silently create multiple playlists or rely on observed acceptance beyond documented limits.

Keep the candidate timestamps and chosen boundaries usable by v1.0, but do not build a generic segmentation framework in v0.1.

```changes

```

### v1.0: Review split candidates

**Today after v0.5:** Silence candidates are selected automatically.

**Proposed:** Use the same silence candidates to let the user listen from five seconds before to five seconds after a proposed split and choose the boundaries before delivery. Clamp previews at the start and end of the book. Do not introduce a second detection algorithm for the review screen.

Before specifying this release, decide how alternate candidates are presented, which choices persist, how track-limit validation constrains choices, and whether previews are bounded playback of the master or temporary snippets. Free-form waveform editing is not agreed scope.

```changes

```

## v0.1 acceptance cases

Every numbered case requires automated coverage; real-provider checks supplement it. Connection cases C1-C5 belong to the provider spec rather than being duplicated here.

1. **D1 - Eligibility:** A ready, owned, supported master below 3,600 seconds and within the byte ceiling can be accepted. Processing, failed, missing, unreadable, malformed, oversized, unknown-duration, exactly-3,600-second, and longer books cannot be delivered. The worker rechecks the file before upload.
2. **D2 - Durable acceptance:** Connection admission, delivery acceptance, and its job commit together or none commit. Double clicks, concurrent tabs, direct repeated action calls, reconnects, restarts, and replayed jobs cannot create competing deliveries or replace the pinned credentials. Browser closure does not stop the accepted job.
3. **D3 - Media upload:** The client streams the correct owned file with its checksum and media type. Null upload URLs reuse the returned upload ID without PUT. No local conversion occurs, TLS checks remain enabled, and bearer credentials are never forwarded to the signed upload host.
4. **D4 - Transcoding:** Pending, ready, rejected, malformed, rate-limited, and timed-out results are handled within finite bounds. `loudnorm=false` is supplied. Invalid or over-limit returned media information prevents playlist creation.
5. **D5 - Playlist creation:** Create sends no `cardId`, contains exactly one chapter and one audio track, uses the transcoded reference and metadata, and saves the returned playlist association. Long titles receive a valid bounded destination title without changing library metadata.
6. **D6 - Cover:** An available saved cover is uploaded and referenced. Absent, unreadable, or refused cover yields a usable audio-only playlist with an appropriate warning, without refetching the original URL or retrying successful audio.
7. **D7 - Duplicate safety:** An active or delivered identity cannot be sent again. A safe pre-create failure can retry using the same identity. A timeout, crash, or local write failure across the create boundary blocks blind retry; a replayed worker never clears the dispatch guard or creates another playlist.
8. **D8 - Detail page:** Acceptance disables Send to Yoto, success shows the stored association, and failure/unknown results show bounded actionable text. Navigation and reload restore the persisted behavior. No percentage, stage, elapsed-time display, or progress screen appears.
9. **D9 - Isolation:** Every delivery outcome leaves the audiobook's metadata, ready state, master bytes, download, and import execution unchanged. Delivery uses its own queue, and no import completion automatically enqueues it.

The first delivery slice includes the minimal Send/result controls with its real worker path. Do not leave all UI work until the HTTP client and delivery backend are complete. Later slices improve outcome coverage and optional artwork without adding progress UI.

## Implementation conventions

Extend the existing application; do not regenerate it. Technical HTTP and media operations return results; Ash actions own delivery acceptance, transition guards, associations, and retry eligibility. Controllers, LiveViews, and workers do not own a parallel business workflow. Credential writes belong to `yoto-connection`.

Project structure:

- `backend/lib/sound_shelf/yoto.ex` and `backend/lib/sound_shelf/yoto/`: shared Yoto domain, planned delivery resource/actions/worker and narrow technical client.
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

### Implementation gates

- The two-resource design remains approved across the two capabilities. Duplicate prevention must use the small status-transition design above, with manual handling of exceptional unknown outcomes.
- The connection provider must meet its consumer contract before delivery consumes real credentials; delivery does not own its OAuth deployment decisions.
- Before the first real delivery, verify the signed upload hostname policy and MYO byte-limit interpretation. Proposed policy: approved Yoto upload hostnames only, HTTPS port 443, no userinfo or redirects, no bearer forwarding. If the actual service needs a different policy, stop for approval.
- Validate the actual transcode response, channel representation, accepted source formats, and minimal playlist payload. The cache's schema, examples, and upload guide disagree in places; do not guess a permissive payload or depend on undocumented endpoints.

The implementation plan is [[tasks/plan.md]]. Tasks are tracked in GitHub Issues #165-#177, with an ordered link index in [[tasks/todo.md]]; review checkpoints remain in the plan. The capability map now indexes both module specs before implementation. Keep operation/system-design documentation in step with implementation, and do not overwrite unrelated work.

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
