# Spec: Audiobook backend

- Module id: `audiobook-backend`
- Status: Approved by the user
- Depends on: none
- Initiative: [SPEC.md](SPEC.md)

## Objective

Accept approved completed-HLS recordings and local audiobook uploads, process them durably without browser involvement, and retain one verified master. Provide the shared contract consumed by the web library and extension without introducing source-specific workflows.

## Tech stack

Use the existing Phoenix/Ash/Postgres application, AshStateMachine, and external FFmpeg/FFprobe. Expose the approved Ash actions with AshJsonApi and its native JSON:API conventions. Add Oban for durable execution in the same application.

API design references: [AshJsonApi getting started](https://ash-json-api.hexdocs.pm/getting-started-with-ash-json-api.md), [domain routing DSL](https://ash-json-api.hexdocs.pm/dsl-ashjsonapi-domain.md), and [JSON:API errors](https://ash-json-api.hexdocs.pm/errors.md). Configure the domain/resource extensions and explicitly allowlisted routes; retain business rules in the shared Ash actions. Do not add a parallel plain-JSON controller contract.

## Provider contracts

### Ash domain

`SoundShelf.Library` owns acceptance, reads, retry, and internal lifecycle/activity actions. Existing operations include `accept_upload`, `get_audiobook`, `list_audiobooks`, `record_activity`, `mark_ready`, `mark_failed`, and `retry`; add HLS acceptance through an explicit action/interface.

- Acceptance inputs: required nonblank `title` and `author`; optional text `series`, details-page `source_url`, and `cover_image_url`; plus either required `playlist_url` for HLS or an approved staged file for uploads.
- Title/author/series use the existing 512-character limits; URLs use a bounded length. Reject unknown privileged inputs, including state, activity, master paths, storage paths, errors, and execution data.
- HTTP clients never choose paths. A trusted acceptance boundary stages uploaded bytes and reserves a sanitized relative directory before invoking the resource action. Internal staged-file references are not an HTTP contract.
- Return `{:ok, audiobook}` or `{:error, error}`. Reads return records/page results using the repository's Ash conventions; list newest first with a stable tie-breaker and bounded pagination.
- Both clients use these same actions. LiveViews may call the domain directly rather than proxying through JSON.
- Internal lifecycle actions accept trusted private arguments, not client-controlled proof of verification. The processing coordinator verifies files; the resource itself does not run filesystem or FFmpeg operations.

### Upload formats

Initially accept only MP3 audio in MP3 files (`.mp3`) and AAC audio in MPEG-4/M4A files (`.m4a`). Validate the actual container and audio codec server-side; a filename or client MIME type is not proof. Reject other formats clearly and expand the list only when a real input requires it.

Keep one backend-owned allowlist for validation and web upload guidance. Do not add a format registry, configurable conversion matrix, or multi-file upload workflow.

### Extension HTTP boundary

This backend-only milestone exposes exactly three operations through AshJsonApi:

- `POST /api/audiobooks`: accept an approved HLS import through the HLS acceptance action.
- `GET /api/audiobooks/:id`: read one audiobook and its operational status through the shared read action.
- `PATCH /api/audiobooks/:id/retry`: invoke the existing guarded retry action on a failed audiobook, not a general update action.

Do not expose an index/list route, uploads, metadata editing, deletion, or internal activity/publication/failure transitions. The web library may continue using domain actions directly. This milestone includes backend tests and contract documentation, not extension code or installed-extension submission verification.

Use JSON:API resource type `audiobooks`, string UUIDv7 `data.id`, snake_case attribute names, and `application/vnd.api+json` for request bodies and responses. Clients send `Accept: application/vnd.api+json`. This replaces the previous custom plain-JSON request/response/error format and its 202-only acceptance rule; no compatibility adapter is required.

#### HLS submission

`POST /api/audiobooks` accepts a JSON:API resource document:

```json
{
  "data": {
    "type": "audiobooks",
    "attributes": {
      "title": "The Long Book",
      "author": "A. Writer",
      "series": null,
      "source_url": "https://example.com/books/the-long-book",
      "cover_image_url": null,
      "playlist_url": "https://media.example.com/book/playlist.m3u8"
    }
  }
}
```

Missing optional fields and explicit null both mean absent. `playlist_url` is distinct from the source details page. No client-selected ID, filename, state, acquisition-kind selector, or filesystem path is accepted. HLS is implied by this operation. Reject unknown or privileged action inputs rather than permitting general resource creation.

On committed acceptance, use AshJsonApi's native creation response, HTTP 201, with the created resource. The following shows the required identity, initial state, and web link; the shared safe status attributes described below may also be returned:

```json
{
  "data": {
    "type": "audiobooks",
    "id": "<uuidv7>",
    "attributes": {
      "state": "processing",
      "web_path": "/audiobooks/<uuidv7>"
    }
  }
}
```

`web_path` is a same-application relative path identifying this audiobook, not a storage or download path. HTTP 201 means the audiobook and runnable Oban job committed, not that remote access or processing succeeded. Invalid/live/inaccessible sources discovered during acquisition become visible import failures.

Creation is not idempotent: a repeated approval may create another library entry. Do not advertise an idempotency key or automatically replay a timed-out request. Clients must distinguish explicit rejection from unknown acceptance and direct the user to the web library before submitting again. There is no API listing endpoint for resolving an unknown creation outcome.

#### Individual status

`GET /api/audiobooks/:id` returns HTTP 200 with one JSON:API audiobook resource. Include these safe read-only attributes:

- `state`: `processing`, `ready`, or `failed`.
- `execution_status`: queued, running, or retry-wait information derived from actual Oban execution, not inferred from activity alone. Document the exact serialized values in the implementation contract; use null when no execution information is available, including after job pruning. Do not expose raw job records, arguments, or history.
- `activity`: acquiring, preparing, or verifying when applicable; it must not imply that queued/retry-wait work is currently running.
- `audio_error`: bounded, sanitized audio failure details, or null.
- `cover_warning`: bounded, sanitized cover warning independent of audio success, or null.
- `web_path`: the same-application relative audiobook page path.

These are the API projection of shared domain state/execution information, not a second status store or workflow. Do not serialize storage/master/staging paths, signed source/playlist/cover URLs, subprocess output, or private execution data. Explicitly restrict readable fields; default response field selection alone must not let clients request sensitive attributes using JSON:API sparse fieldsets or includes. Unknown IDs return 404.

#### Failed-import retry

`PATCH /api/audiobooks/:id/retry` uses the native JSON:API update envelope with `data.type: "audiobooks"`, `data.id` matching the path ID, and an empty `data.attributes` object. Accept no metadata, URL, state, path, or execution changes. A successful HTTP 200 response returns the same audiobook resource with its updated status; it means the failed → processing transition and new job insertion committed, not that processing completed.

Use the existing transactional retry rules: preserve identity, approved metadata and directory; allow retry only for failed items; prevent concurrent requests from creating duplicate active jobs. Reject unknown IDs, type/ID mismatches, extra action inputs, and retries of non-failed items with JSON:API errors and no mutation. Retry is an explicit user action, not automatic resubmission; after an uncertain retry response, read this audiobook's status before approving another retry. Do not introduce idempotency infrastructure.

#### Errors

Use AshJsonApi's native top-level `errors` array, with safe `status`, `code`, `title`, `detail`, and field `source.pointer` where applicable. For example:

```json
{
  "errors": [
    {
      "status": "422",
      "code": "invalid_attribute",
      "title": "InvalidAttribute",
      "detail": "is required",
      "source": {"pointer": "/data/attributes/title"}
    }
  ]
}
```

Use the package's native error mappings for invalid JSON:API documents, field validation, resource lookup, and action failures; document and test actual status/code mappings for all three routes rather than adding a competing error envelope. Boundary failures use 400 for malformed JSON, 403 for rejected request origins/protections, 415 for unsupported content type, 503 for recognized temporary acceptance failure, and 500 for unexpected failure, with JSON:API error documents. Do not expose raised exceptions, raw command output, signed URLs, credentials, or absolute storage paths in errors or logs.

### Browser-request protection

Keep Phoenix CSRF/session protections for web mutations and LiveView connections. The API retains the existing private-network access boundary: do not add accounts, API keys, tokens, or another authentication system. Require the non-simple header `X-Sound-Shelf-Client: extension` on all three API operations and `Content-Type: application/vnd.api+json` on submission and retry requests. Apply the same trusted-origin and preflight rules to all three routes; the status GET has no request body. Reject supplied origins outside an explicitly configured set of trusted extension origins; do not reflect arbitrary origins or allow wildcard CORS. Preflight must not authorize untrusted websites. If Chrome omits Origin on a privileged extension request, permit only the protected non-simple request shape, never simple cross-site form submissions. Header/origin checks prevent website-triggered requests; they are not credentials or a replacement for the external network boundary.

The configured extension ID/origin and base URL are local configuration, not a public account system. Prove the actual installed Chrome request behavior and test hostile-origin, absent-origin simple-request, and preflight cases.

### Master access

The web application provides `GET /audiobooks/:id/download`. Resolve an existing audiobook's owned master server-side; never accept a path query parameter. Ready items return the stored master with a safe attachment filename and appropriate media type. Unknown IDs return 404; non-ready items return 409; a missing/unreadable ready master produces an actionable unavailable response, not an empty or partial successful download. Do not expose storage roots as a static directory.

## Persistent model and lifecycle

Extend `Library.Audiobook` in the `audiobooks` table rather than replacing it. Required data is UUIDv7 identity, title, author, acquisition kind (`hls` or `upload`), state, storage directory, and creation/update timestamps. Optional data is series, details-page source URL, cover URL/path/error, activity, last audio error, and master path. Title, author, and series are text fields. Playlist and durable upload-staging references depend on acquisition kind.

Use Ash validations and suitable database constraints for these invariants:

- States: `processing`, `ready`, `failed`. Creation starts processing; dedicated atomic actions check persisted state for processing → ready, processing → failed, and failed → processing. General updates cannot change state.
- Activities: acquiring, preparing, verifying. Queued/retry-wait/running information comes from actual job execution, not a stale activity value alone. Activity updates must reject stale workers after completion/failure.
- HLS requires a playlist URL; its constraints must not require an upload reference. Uploads retain their durable source and staging reference until successful processing and cleanup; a ready item may still have a staging reference when cleanup fails. Constraints must permit clearing that reference after completion.
- Ready requires the owned, published, verified master.
- Approved metadata is editable only before acceptance. After acceptance it and the reserved directory are immutable, including during processing/retry.
- Storage directories are unique; master references are unique when present.
- No separate author, series, chapter, cover, file catalogue, or import-history tables. Chapters remain in the master; file/cover references belong to the audiobook. The logical Oban relationship is `audiobook_id` in job args, not a foreign key requiring permanent execution history. Oban may prune jobs without affecting the library.

Post-import metadata editing is deferred; it must eventually use the existing master, not require reacquisition or a reimport-and-delete workflow. No deletion behavior is agreed.

## Execution, preparation, and storage

### Acceptance and retries

- Keep long-running media/filesystem work outside database transactions. Short Ash actions persist activity and lifecycle updates; database side effects use action hooks and participate in the corresponding record transaction. Acceptance reserves the directory and, for uploads, durably stages the source before making the job runnable.
- Acceptance commits the record and Oban insertion together; failed acceptance leaves no runnable orphan job. Attempt safe cleanup of owned staging/reservations if acceptance fails; log cleanup failures rather than building an orphan-file recovery system.
- One end-to-end job per execution, import queue concurrency one. Proposed ordinary default: three total automatic attempts including the initial attempt. Use Oban's standard retry/recovery facilities. Ordinary processing failures become failed items after exhaustion and expose manual retry.
- Rare hard crashes may leave an audiobook needing manual intervention. Document a short operator procedure to inspect execution, confirm no worker/subprocess is still active, and safely use the existing lifecycle/retry actions. Do not guarantee automatic application-state repair after every interruption or add a custom reconciliation subsystem.
- Manual retry transactionally connects the state change and job insertion, preserves the audiobook/metadata/directory, and prevents duplicate active jobs. An incomplete attempt repeats acquisition/preparation; no segment recovery or stage checkpoints.
- Expired or inaccessible HLS URLs appear as ordinary import failures. A dedicated URL-refresh workflow is not part of the initial version.

### Media preparation

- Acquire HLS through a small standalone in-application client; do not let FFmpeg download playlists, keys or segments. Use FFmpeg only for restricted local probing/remuxing with stream copying into a compatible intermediate container. The client fetches the playlist and its key eagerly and then streams the ordered segments lazily, parses the playlist with the locked `HLS` dependency and makes every request with `Req`. There is no custom parser, no custom transport, no custom name resolution and no custom TLS handling. The producer writes the acquired segments into one owned local scratch file, probes that file for its codec and remuxes it into the fixed source name; it does not probe or decode every segment, it does not run a shared overall deadline over the acquisition, and it does not check the acquired duration against the playlist. The codec and the container of the produced file are validated by the existing storage completion path.
- Start with the operator-supplied PubHub recording's observed shape: a completed version-3 media playlist, finite MPEG-TS segments, and ordinary identity `AES-128` encryption with one HTTPS key URI and an explicit IV. The playlist is served by its own playlist host and its segments and key by its segment host; the client is not tied to that source. The recording is not fixed: an earlier inspection found five segments and 520.935 s declared, and a later acquisition found 67 segments and 8035.301 s declared. The standalone application fetcher was exercised against that authorized recording with the ordinary public key and produced an AAC source in M4A of 8035.300 s from a declared 8035.301 s, with no chapters, no artwork and no usable tags in the recording. That is evidence for the standalone acquisition only; it is not a publication, a normalization result or proof that the recording contains an entire audiobook. Keys and segment URLs may contain signed query parameters and must not be logged or committed. Fetching an ordinarily available HLS key is allowed for the authorized recording; authentication/DRM bypass remains prohibited.
- Require a valid, nonempty selected media playlist snapshot containing `EXT-X-ENDLIST` and acquire exactly its ordered segments; reject ongoing/live streams. Initial support need not include masters/variants, alternate renditions, key rotation, implicit IVs, byte ranges, fragmented-MP4 maps, discontinuities, or other playlist variations not needed by that source. Reject unsupported acquisition-affecting features clearly instead of silently ignoring them. Expand only for demonstrated inputs; if master support is later added, selection must be deterministic and tested. Do not infer chapters from segments.
- Source MP3 produces an MP3 master; source AAC produces AAC in M4A. Uploads use the narrow list above. Report other codecs as unsupported until an actual need justifies a policy; do not silently convert every input to AAC.
- Normalize audiobook masters to -16 LUFS, without a lossy intermediate encode or an extra audio encode for artwork. Choose straightforward encoder settings and record them with real-import evidence. The first real-source observation is that the authorized recording measures -20.99 LUFS and -2.76 dBTP true peak, and the current preparation settings refuse it with `:true_peak_too_high`; the normalization settings therefore still need a real-source decision in the durable track. Do not introduce a format picker, music policy, dynamic-compression controls, or stereo controls.
- Entered title and author take precedence over source tags. Apply supplied optional metadata and preserve other existing metadata and available chapters where supported. Inspect/probe the audio rather than assuming the playlist contains metadata; document straightforward tag-mapping defaults during implementation.
- Preserve existing artwork where practical. When a cover URL is supplied, download and validate bounded image content, keep the image beside the master, and attempt embedding with FFmpeg. Successfully embedded supplied artwork replaces existing artwork. On download/embedding failure, retain usable audio, existing artwork where practical, and any successfully downloaded cover; record a separate warning without failing or retrying the audio import.

### Publication and cleanup

- Store masters as `Author/Book title/Book title.mp3` or `.m4a`, with an optional adjacent cover. Keep series in metadata, not an extra directory level. Sanitize on the server; distinguish collisions with a suffix on the book directory; persist the chosen directory for retries. Reserve it before the eventual codec is known. Store relative references independent of mount paths; the cover filename/format need not be fixed.
- Create temporary masters on the destination filesystem. Check acquisition and processing results, then verify the expected codec/container, nonzero plausible duration relative to the acquired input or playlist where reliable, and decodable audio before atomic publication. Check metadata, available chapters, and normalization with automated fixtures and representative real imports. Detect known corruption and obvious processing truncation; do not promise to prove that the supplied recording contains the entire original audiobook.
- A database transition and filesystem rename cannot commit together. If execution runs again, recognize a previously published owned master after verification and finish the ready update without encoding again. Do not treat a partial or arbitrary existing file as a completed master. This safe retry path does not require an automatic reconciliation system.
- Publish the verified master, mark the audiobook ready, then attempt cleanup of owned temporary/source files. Failed uploads retain their durable source for retry. Cleanup is best-effort: log failure, leave the audiobook ready, and return job success without scheduling another acquisition/encode. Occasional leftover files are acceptable; no cleanup worker or periodic sweep is required.
- Keep an upload's staging reference through `mark_ready`; clear it through a dedicated internal action only after deletion succeeds or the owned file is confirmed already absent. If that update fails, log it and retain the ready state.

## Security and resource limits

Assets include the stored collection, database, and private homelab services. Trust boundaries include HTTP/LiveView inputs, page-derived URLs/metadata, remote playlists/images/redirects, uploaded media, subprocess output, and derived filesystem paths.

- Remote fetching is limited to ordinary HTTPS URLs. A playlist, key or segment URL is accepted when it is an HTTPS URL with a nonempty hostname, no userinfo and either no port or the default port 443. A non-HTTPS scheme, a URL with credentials and a URL with a port other than 443 are refused before a request is made. The client is not tied to a particular source or host and there is no host allowlist. This is a URL check, not a network-level control: it does not resolve, pin or inspect addresses, and it does not refuse a private or mixed DNS answer set, a rebound name or a redirect target.
- The TLS behavior of a fetch is the ordinary behavior of the `Req`/`Mint` stack: the certificate chain and the hostname are verified and an invalid certificate fails the request. Do not disable that verification, and do not add a custom trust store, certificate pinning or a custom TLS implementation.
- The earlier generic fetch policy — public-address enforcement, mixed-DNS refusal, rebinding protection and per-connection address pinning — was explicitly withdrawn by the operator in favor of this simpler client. Do not claim those controls, do not reintroduce them silently, and do not describe the ordinary URL validation as one of them. A future change to the fetch policy is a decision for the operator.
- Treat `source_url` as metadata, not a page to scrape. Do not add DRM bypass, browser-cookie forwarding, or sign-in automation. The client sends no authorization header and no cookie.
- Run FFmpeg/FFprobe with argument arrays, no interpolated shell commands. Restrict protocols for local-file probing/processing so malicious uploads cannot cause network or arbitrary filesystem reads.
- Require finite configurable upload, image, playlist, redirect, network, and subprocess limits; document chosen defaults during implementation. Reject oversize inputs clearly and stop hung/failed subprocesses without leaving uncontrolled child processes.
- Canonicalize and check paths under configured roots, including symlinks and ownership before deletion/publication. Never overwrite another audiobook or expose staging files.
- Render metadata as escaped text. Bound stored/displayed diagnostics and redact sensitive URLs/query tokens, credentials, and private paths from logs and errors.

### Personal-use supplied-cover policy

The operator explicitly approved this simpler profile instead of connection-pinned fetching and a hardened image-decoder subsystem. The following image-specific limits apply to supplied covers; HLS uses the separately approved ordinary-HTTPS client described above.

- Use Req with normal certificate-chain/hostname verification. Accept HTTPS on port 443, reject credentials and obvious private/local IP literals, and recheck the URL policy on each of at most three manual redirects. Do not add a custom transport or claim DNS-rebinding/actual-peer protection: Req performs ordinary hostname resolution, and hostname destinations may resolve to private addresses. Use operator-approved cover URLs rather than treating this as an arbitrary hostile-URL fetch service.
- Cap accumulated response bodies at 10 MiB. Use finite connection/pool/request/receive timeouts and a nominal 30-second remaining budget sampled between hops; an in-flight hop may overrun that budget. Do not claim a hard total deadline.
- Check image Content-Type and basic JPEG/PNG signatures, terminators and supported dimension bounds. This is not full structural validation, animation detection, decoder-bomb prevention or aggregate-memory isolation. Keep local FFmpeg protocol restrictions and finite processing timeouts when attempting embedding.
- Store covers in checked private owned storage without overwriting existing files. Download/embedding failure remains a separate warning and never invalidates usable audio or consumes an audio retry.
- Document these accepted personal-use limits. Do not add DNS pinning, a custom decoder or a sandbox framework merely to satisfy the superseded stronger cover profile. HLS retains its separately approved ordinary-HTTPS policy and standalone-producer contract.

## Testing strategy and acceptance criteria

Use ExUnit, existing DataCase/ConnCase, Postgres constraint tests, Oban testing helpers, isolated temporary directories, and generated/redistributable short MP3/AAC fixtures. Exercise actual FFmpeg for media integration tests. The HLS client is exercised through `Req.Test`, so no public source and no hostile resolver are contacted. Never commit real signed URLs or library content.

Automated tests must cover every case below:

1. **B1 — Acceptance:** HLS and upload acceptance require approved metadata and valid source inputs, reject privileged fields, and commit the intended record/job together or neither. Failed staging/commit leaves no runnable orphan job; best-effort file cleanup touches only owned paths and logs failures.
2. **B2 — Durable serial execution:** Browser/request completion does not stop work; two accepted imports queue and only one acquires/prepares at a time. Queued/retry-wait work is distinguishable from running activity.
3. **B3 — Acquisition:** Supported ended-media HLS fixtures, including unencrypted and ordinary identity AES-128 MPEG-TS, acquire their expected audio. Live, inaccessible, malformed and unsupported inputs, including master/variant playlists in the initial subset, fail clearly. Successful variant acquisition is deferred until that support is explicitly approved. Uploads accept the specified MP3/M4A codec-container pairs, reject mismatches/other formats, and retain staging through request termination and failed attempts.
4. **B4 — Masters:** MP3/AAC outputs use the stated formats, normalize to the stated target within documented fixture tolerances, apply entered title/author and supplied optional tags, preserve supported source metadata/chapters, and avoid unnecessary lossy intermediate/artwork encoding. Verify successful processing, plausible duration, and decodable audio; reject known corrupt output and obvious duration mismatches in fixtures. No claim of original-book completeness is made.
5. **B5 — Covers:** Existing artwork is preserved where practical, and successful supplied artwork replaces it. Download/embedding failure retains usable audio/cover candidates, records a separate warning, and does not consume whole-import retries.
6. **B6 — Storage:** Traversal/symlink/ownership attacks and name collisions cannot overwrite or expose another book. Relative readable paths are reused on retry. Only verified masters can be downloaded by audiobook ID.
7. **B7 — Retry and cleanup:** Ordinary failures exhaust bounded retries and become failed; concurrent manual retries cannot start duplicate active jobs. A rerun after publication verifies/reuses the owned master without reacquisition/encoding. Cleanup failure leaves the audiobook ready and the job successful; upload references clear only after successful deletion/already-absent confirmation. Rare hard-crash intervention is documented, not an automatic-repair guarantee; test the guarded lifecycle actions used by that procedure.
8. **B8 — API contract and request protection:** Exercise actual AshJsonApi routes for HLS submission, individual status, and retry, including native media type/envelopes, resource type/identity, 201 creation, 200 reads/retries, field error pointers, malformed/unknown/privileged inputs, type/ID mismatches, missing resources, and safe errors. Status distinguishes queued/running/retry-wait from activity and exposes safe failures/cover warnings without leaking sensitive fields, including through sparse fieldsets/includes. Retry preserves identity/metadata/directory, rejects non-failed items, and concurrent retry requests cannot enqueue duplicate active jobs. Content-type/header/origin checks, CORS preflight, unsafe website submissions, and privileged-action isolation behave as specified. No list, upload, general update, delete, or internal lifecycle route is exposed. Rejected acceptance has no side effects; unknown acceptance/retry is not advertised as safely replayable.
9. **B9 — Fetch policy:** A playlist, key or segment URL that is not an ordinary HTTPS URL — a non-HTTPS scheme, a URL with credentials, a URL with a port other than 443 or a URL without a hostname — is refused before a request is made, while an ordinary HTTPS URL on any host is accepted. The ordinary certificate and hostname verification of the `Req`/`Mint` stack applies to every request that is made. No address-level, mixed-DNS or rebinding control is claimed or tested. Supplied covers test the personal-use image profile above, including its URL/redirect checks, normal TLS settings, response limits, safe storage and separate warnings.
10. **B10 — Limits and isolation:** Oversize/invalid uploads/images, finite timeouts, nonzero subprocess exits, malformed probe output, secret redaction, and malicious media references fail safely without shell execution or unauthorized reads/fetches. Supplied-cover image checks follow the accepted basic-validation profile above, not exhaustive malformed-image rejection or aggregate decoder-memory isolation.

For the API milestone, document executable submission/status/retry examples, configuration, safe response fields, and observed success/error status codes. Verify the three HTTP operations against the running backend without changing the extension or saving private URLs. Installed-extension request behavior remains a required later integration check, not something mocked API tests establish.

Also verify a real completed HLS audiobook and a real supported local upload end-to-end, inspect/play/download the resulting masters, and document observed metadata, chapters when available, normalization, and errors.

## Boundaries

- **Always:** Honor [initiative boundaries](SPEC.md#boundaries), use shared Ash rules, retain verified usable masters, and test ordinary retry, safe publication, and cleanup-failure behavior.
- **Ask first:** Add an unsupported codec policy, new source-specific logic, extra dependencies/schema beyond this contract, or change acquisition/access/security policy.
- **Never:** Accept arbitrary client paths, expose internal transition actions over HTTP, pass browser sessions to sources, overwrite owned files, publish partial masters, or fetch a URL that the ordinary HTTPS validation refuses.
