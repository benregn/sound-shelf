# Spec: Audiobook backend

- Module id: `audiobook-backend`
- Status: Approved product contract; implemented behavior and verification status are stated separately below
- Depends on: none
- Initiative: [SPEC.md](SPEC.md)

## Objective

Accept approved completed-HLS recordings and local audiobook uploads, process them durably without browser involvement, and retain one verified master. Provide the shared contract consumed by the web library and extension without introducing source-specific workflows.

This file distinguishes three things:

1. the approved product contract — what the backend is authorized and expected to do;
2. implemented behavior — what the merged code currently does; and
3. verification status — what automated tests or dated tracked records establish.

A passing test establishes the behavior it exercises, not a broader provider, browser, playback, or original-book completeness claim.

## Tech stack

Use the existing Phoenix/Ash/Postgres application, AshStateMachine, Oban, and external FFmpeg/FFprobe. The JSON:API boundary uses AshJsonApi and its native JSON:API conventions. Do not add a parallel plain-JSON controller contract.

API design references: [AshJsonApi getting started](https://ash-json-api.hexdocs.pm/getting-started-with-ash-json-api.md), [domain routing DSL](https://ash-json-api.hexdocs.pm/dsl-ashjsonapi-domain.md), and [JSON:API errors](https://ash-json-api.hexdocs.pm/errors.md). Configure the domain/resource extensions and explicitly allowlisted routes; retain business rules in the shared Ash actions.

## Provider contracts

### Ash domain

[`SoundShelf.Library`](backend/lib/sound_shelf/library.ex) owns acceptance, reads, retry, ready-media reads, chapter operations, and internal lifecycle/activity actions. Existing operations include `accept_upload`, `accept_hls`, `get_audiobook`, `list_audiobooks`, `execution_status`, `record_activity`, `mark_ready`, `mark_failed`, `retry`, and the server-owned ready-media reads described below.

- Acceptance inputs: required nonblank `title` and `author`; optional text `series`, details-page `source_url`, and `cover_image_url`; plus either required `playlist_url` for HLS or an approved staged file for uploads.
- Title/author/series use the existing 512-character limits; URLs use a bounded length. Reject unknown privileged inputs, including state, activity, master paths, storage paths, errors, and execution data.
- HTTP clients never choose paths. A trusted acceptance boundary stages uploaded bytes or reserves a sanitized relative directory before invoking the resource action. Internal staged-file references are not an HTTP contract.
- Return `{:ok, audiobook}` or `{:error, error}`. Reads return records/page results using the repository's Ash conventions; list newest first with a stable tie-breaker and bounded pagination.
- Both browser and extension clients use these same acceptance rules. LiveViews may call the domain directly rather than proxying through JSON.
- Internal lifecycle actions accept trusted private arguments, not client-controlled proof of verification. The processing coordinator verifies files; the resource itself does not run filesystem or FFmpeg operations.

### Upload formats

Initially accept only MP3 audio in MP3 files (`.mp3`) and AAC audio in MPEG-4/M4A files (`.m4a`). Validate the actual container and audio codec server-side; a filename or client MIME type is not proof. Reject other formats clearly and expand the list only when a real input requires it.

Keep one backend-owned allowlist for validation and web upload guidance. Do not add a format registry, configurable conversion matrix, or multi-file upload workflow.

### Extension HTTP boundary

The implemented API exposes exactly these AshJsonApi routes from [`SoundShelf.Library`](backend/lib/sound_shelf/library.ex):

- `POST /api/audiobooks` → `:accept_hls_submission`.
- `GET /api/audiobooks/:id` → `:read`.
- `PATCH /api/audiobooks/:id/retry` → `:retry`.

[`accept_hls_submission`](backend/lib/sound_shelf/library/audiobook.ex) is a server-side adapter into the shared trusted HLS acceptance: the approved metadata arrives as ordinary action arguments, the server makes the reservation, and the same acceptance transaction and job insertion commit the record. It is not a parallel workflow and it cannot accept an ID, state, path, reservation, or storage root.

Use AshJsonApi's native conventions: resource type `audiobooks`, string UUIDv7 IDs, snake_case attributes, `application/vnd.api+json`, and top-level `errors`. Do not add a custom JSON envelope. Do not expose listing, uploads, general updates, deletion, downloads, or internal lifecycle actions. [`backend/test/sound_shelf_web/api/audiobook_test.exs`](backend/test/sound_shelf_web/api/audiobook_test.exs) asserts the allowlisted operation set and rejects other operations.

#### HLS submission

`POST /api/audiobooks` accepts the public inputs of `accept_hls`:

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

Return native HTTP 201 with the created resource after the record and Oban job commit. Creation is not idempotent. Processing happens later through the existing worker. The API expresses durable acceptance only; it never means completed audio.

#### Individual status

`GET /api/audiobooks/:id` returns HTTP 200, or 404 for an unknown ID. The fixed projection exposes only `state`, `execution_status`, `activity`, `audio_error`, `cover_warning`, and `web_path`, plus the resource ID/type. It reuses the existing execution projection and safe diagnostics; it does not expose storage paths, source URLs, raw Oban jobs, or another status store.

#### Failed-import retry

`PATCH /api/audiobooks/:id/retry` uses a normal JSON:API update document with matching `data.id`, `data.type: "audiobooks"`, and empty `data.attributes`. It accepts no other changes.

Return HTTP 200 with the updated resource after the existing failed → processing transition and job insertion commit. A non-failed item is rejected without mutation. Keep the existing retry transaction and duplicate-job guard.

#### Errors

Use AshJsonApi's native errors and status mappings. Test the normal validation and not-found cases, but do not build a separate error-handling layer or an exhaustive error-code matrix. Responses must not include exceptions, command output, credentials, signed URLs, or storage paths.

### Minimal request protection

The approved API boundary requires the extension request marker `X-Sound-Shelf-Client: extension` on all three API routes and the native JSON:API content type on mutations. Requests without the marker receive 403 before running an action. The extension does send that marker with `Content-Type: application/vnd.api+json` and `Accept: application/vnd.api+json` ([`extension/src/lib/submit-import.ts`](extension/src/lib/submit-import.ts)).

Test the marker's presence and absence and the mutation content type. The merged backend code currently implements the three allowlisted routes and JSON:API media-type handling, but no router, pipeline, or test enforces the marker or returns 403 when it is absent. That enforcement and those protection tests remain residual implementation gaps in the approved contract, not verified behavior or a rescope. Do not claim a broader hostile-request or preflight matrix either way.

The private LAN/Tailscale boundary remains the access control. Keep the existing Phoenix web CSRF/session protections. Do not add accounts, API tokens, a custom origin allowlist, a CORS framework, or wildcard CORS. Installed-extension verification reached the local backend from an extension page with the configured host permission and no CORS change; see the [installed-extension end-to-end record](extension/docs/verification.md#installed-extension-end-to-end-same-day-authorized-run).

### Master access

The web application provides `GET /audiobooks/:id/download` and the chapter-preview route `GET /audiobooks/:id/preview`. Both resolve an existing audiobook's owned master server-side; neither accepts a path query parameter. Ready items return the stored master with a safe filename and appropriate media type: attachment for download, inline with single byte ranges for preview. Unknown IDs return 404; non-ready items return 409; a missing/unreadable ready master produces 503, not an empty or partial successful download. Do not expose storage roots as a static directory.

The server-owned ready-media reads are [`ready_master`](backend/lib/sound_shelf/library/audiobook/actions/ready_master.ex), [`probed_master`](backend/lib/sound_shelf/library/audiobook/actions/probed_master.ex), and [`master_download`](backend/lib/sound_shelf/library/audiobook/actions/master_download.ex), with the shared readability/probe pieces in [`MasterProbeGate`](backend/lib/sound_shelf/library/master_probe_gate.ex). They are trusted server contracts, not client-supplied paths or one indistinguishable probe for every caller.

## Private files and trusted module boundaries

The vocabulary for reservations, sources, candidates, masters, private trees, owner markers, stable views, backups, and sweeps lives in [GLOSSARY.md](GLOSSARY.md); the detailed implementation record is [backend/docs/local-media.md](backend/docs/local-media.md). The architecture boundary is enforced by [`.reach.exs`](backend/.reach.exs). Implementation submodules are internal unless the boundary names them public.

- **Library/Ash** owns transactional acceptance, persistent state, metadata, safe lifecycle transitions, and trusted server-side context. It does not perform filesystem or FFmpeg work itself.
- **Media** owns trusted production and verification through the approved Audio probe/runner. A trusted per-call `before_verification` callback runs inside Media at the exact verification point; it can write activity through Library, but it never chooses a destination path and is never client input.
- **Storage** owns private-tree allocation, owner/path/symlink checks, publication, replacement, stable views, and cleanup. HTTP inputs and job arguments never contain absolute paths or caller-chosen destinations.

A prepared candidate is private and is not a master. Initial publication is an exclusive hard link and never an overwrite; the candidate and master share one inode. Verified replacement of an owned file uses an atomic rename. A failed post-rename sync is not proof that the old file remains: the rename already happened, so the caller must inspect the actual file rather than assume rollback.

Cover embedding is a pre-publication candidate replacement without a backup. Chapter writing is the legitimate post-publication master replacement and retains the untouched original as a chapter backup. Yoto delivery and append read through Library and use Storage's bracketed hard-link stable view so size, probe, checksum, and upload observe one version even during replacement. Do not generalize that to every consumer, and do not make implementation submodules public entry points.

### Internal verification contracts

Media has two distinct typed contracts:

- The **source contract** ([`source_contract.ex`](backend/lib/sound_shelf/media/verification/source_contract.ex)) is built from the retained source plus approved metadata. The normalized candidate and an already published master are checked against it for decoded duration, codec/container, sample-rate/channel layout, supported tags, supported chapters, supported artwork, and output loudness/true peak.
- The **preservation contract** ([`preservation_contract.ex`](backend/lib/sound_shelf/media/verification/preservation_contract.ex)) checks a stream-copy remux against its current input: compressed audio must be byte-identical and supported metadata/layout must be unchanged except for the one intended chapter or artwork change.

Neither contract proves that the supplied recording contains the complete original audiobook.

## Persistent model and lifecycle

Extend `Library.Audiobook` in the `audiobooks` table rather than replacing it. Required data is UUIDv7 identity, title, author, acquisition kind (`hls` or `upload`), state, storage directory, and creation/update timestamps. Optional data is series, details-page source URL, cover URL/path/error, legacy activity, last audio error, master path, the private import-stage observation, and the import finish time. Title, author, and series are text fields. Playlist and durable upload-staging references depend on acquisition kind. An import-stage observation is a fixed presentation milestone with the persisted job identity that observed it; it is not a recovery checkpoint, not proof of liveness, and not proof that the named work is still active.

Use Ash validations and suitable database constraints for these invariants:

- States: `processing`, `ready`, `failed`. Creation starts processing; dedicated atomic actions check persisted state for processing → ready, processing → failed, and failed → processing. General updates cannot change state.
- Activities: acquiring, preparing, verifying. Queued/retry-wait/running information comes from actual job execution, not a stale activity value alone. Activity updates must reject stale workers after completion/failure. In the nested JSON:API `execution_status.activity` field, activity means the last recorded milestone of exactly the executing Oban attempt: acquisition maps to `acquiring`, preparation/encoding/publication to `preparing`, and checking stages to `verifying`; legacy untied activity and milestones of older attempts are absent. This is a semantic clarification of the existing field, not a wire-shape change.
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
- One end-to-end job per execution runs on the serial `imports` queue. [`ImportWorker`](backend/lib/sound_shelf/library/import_worker.ex) has three total attempts, including the initial attempt, and the queue concurrency is one on the single queue-consuming application node. Ordinary processing failures become failed items after exhaustion and expose manual retry.
- Rare hard crashes may leave an audiobook needing manual intervention. The operator procedure in [backend/docs/local-media.md](backend/docs/local-media.md#rare-hard-crash-procedure) requires inspecting execution, confirming no worker/subprocess remains active, and using the guarded lifecycle/retry actions. Do not guarantee automatic application-state repair after every interruption or add a custom reconciliation subsystem.
- Manual retry transactionally connects the state change and job insertion, preserves the audiobook/metadata/directory, and prevents duplicate active jobs. Upload retry reuses the retained staged source. Before publication, HLS retry uses the retained recording when it resolves; if no source is recorded or that pre-publication source no longer resolves, the worker acquires the recording again and replaces the stored source reference. Once a master exists, its recorded baseline is never replaced and no recording is acquired under that master; if that baseline no longer resolves, verification fails safely rather than silently downloading a different source. There is no segment recovery or stage checkpoints.
- Expired or inaccessible HLS URLs appear as ordinary import failures. A dedicated URL-refresh workflow is not part of the initial version.

### Media preparation

- Acquire HLS through a small standalone in-application client; do not let FFmpeg download playlists, keys or segments. Use FFmpeg only for restricted local probing/remuxing with stream copying into a compatible intermediate container. The client fetches the playlist and its key eagerly and then streams the ordered segments lazily, parses the playlist with the locked `HLS` dependency and makes every request with `Req`. There is no custom parser, custom transport, custom name resolution, or custom TLS handling. The producer writes the acquired segments into one owned local scratch file, probes that file for its codec and remuxes it into the fixed source name; it does not probe or decode every segment, run a shared overall deadline over the acquisition, or check the acquired duration against the playlist. The codec and container of the produced file are validated by the storage completion path.
- Start with the operator-supplied PubHub recording's observed shape: a completed version-3 media playlist, finite MPEG-TS segments, and ordinary identity `AES-128` encryption with one HTTPS key URI and an explicit IV. The playlist is served by its own playlist host and its segments and key by its segment host; the client is not tied to that source. The recording is not fixed: an earlier inspection found five segments and 520.935 s declared, and a later acquisition found 67 segments and 8035.301 s declared. The standalone application fetcher was exercised against that authorized recording and produced an AAC source in M4A of 8035.300 s from a declared 8035.301 s, with no chapters, artwork, or usable tags in the recording. That is evidence for standalone acquisition only, not publication, normalization, or proof that the recording contains an entire audiobook. Keys and segment URLs may contain signed query parameters and must not be logged or committed. Fetching an ordinarily available HLS key is allowed for the authorized recording; authentication/DRM bypass remains prohibited.
- Require a valid, nonempty selected media playlist snapshot containing `EXT-X-ENDLIST` and acquire exactly its ordered segments; reject ongoing/live streams. Initial support need not include masters/variants, alternate renditions, key rotation, implicit IVs, byte ranges, fragmented-MP4 maps, discontinuities, or other playlist variations not needed by that source. Reject unsupported acquisition-affecting features clearly instead of silently ignoring them. Expand only for demonstrated inputs; if master support is later added, selection must be deterministic and tested. Do not infer chapters from segments.
- Source MP3 produces an MP3 master; source AAC produces AAC in M4A. Uploads use the narrow list above. Report other codecs as unsupported until an actual need justifies a policy; do not silently convert every input to AAC.
- Normalize audiobook masters to `-16 LUFS`, with exactly one lossy audio encode and no lossy intermediate encode or extra audio encode for artwork. MP3 normalization uses a `-2 dBTP` target. AAC normalization uses a `-4.125 dBTP` target so native AAC encoder overshoot still passes the shared encoded gate. These are normalization targets, not the acceptance gate: encoded output must measure within ±1 LU of `-16 LUFS` and at most `-0.95 dBTP` (nominal `-1 dBTP` plus a `0.05 dB` tolerance). When dynamic loudness normalization is needed, bounded calibration runs up to three null-output passes with the exact encode filter chain; calibration writes no media and is not an encode. See [`media/ffmpeg.ex`](backend/lib/sound_shelf/media/ffmpeg.ex) and [`media/verification.ex`](backend/lib/sound_shelf/media/verification.ex).
- Entered title and author take precedence over source tags. Apply supplied optional metadata and preserve other supported metadata and available chapters where supported. Inspect/probe the audio rather than assuming the playlist contains metadata. The supported tag/chapter/artwork contract is implemented in [`media/metadata.ex`](backend/lib/sound_shelf/media/metadata.ex), [`media/chapter_shape.ex`](backend/lib/sound_shelf/media/chapter_shape.ex), and [`media/artwork.ex`](backend/lib/sound_shelf/media/artwork.ex), and detailed in [backend/docs/local-media.md](backend/docs/local-media.md#verified-source-preparation).
- Preserve existing artwork where practical. When a cover URL is supplied, download and validate bounded image content, keep the image beside the master, and attempt embedding with FFmpeg. Successfully embedded supplied artwork replaces existing artwork. On download/embedding failure, retain usable audio, existing artwork where practical, and any successfully downloaded cover; record a separate warning without failing or retrying the audio import.

The dated preparation observations in [backend/docs/local-media.md#observed-results](backend/docs/local-media.md#observed-results) include a retained authorized 61-minute speech M4A that forced dynamic AAC normalization and, after bounded calibration, prepared at `-16.72 LUFS` and `-2.02 dBTP`. That record concerns preparation of a retained local source only; do not conflate it with the earlier standalone HLS acquisition or claim durable publication from it.

### Publication and cleanup

- Store masters as `Author/Book title/Book title.mp3` or `.m4a`, with an optional adjacent cover. Keep series in metadata, not an extra directory level. Sanitize on the server; distinguish collisions with a suffix on the book directory; persist the chosen directory for retries. Reserve it before the eventual codec is known. Store relative references independent of mount paths; the cover filename/format need not be fixed.
- Create temporary masters on the destination filesystem. Check acquisition and processing results, then verify the expected codec/container, nonzero plausible decoded duration relative to the retained source, decodable audio, approved metadata, supported chapters/artwork, loudness, and true peak before publication. Detect known corruption and obvious processing truncation; do not promise to prove that the supplied recording contains the entire original audiobook.
- A database transition and filesystem rename cannot commit together. If execution runs again, recognize a previously published owned master after verification and finish the ready update without encoding again. Do not treat a partial or arbitrary existing file as a completed master. This safe retry path does not require an automatic reconciliation system.
- Publish the verified master, mark the audiobook ready, then attempt cleanup of owned temporary/source files. Failed uploads retain their durable source for retry. Cleanup is best-effort: log failure, leave the audiobook ready, and return job success without scheduling another acquisition/encode. Occasional leftover files are acceptable; no import cleanup worker or periodic intake sweep is required.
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
- Render metadata as escaped text. Bound stored/displayed diagnostics and redact sensitive URLs/query tokens, credentials, and private paths from logs and errors. Dev/test keep native Ecto query logging: a bound SQL param — including an accepted signed playlist or cover URL — renders at debug level, while production disables the default automatic query log. Use synthetic URLs and credentials in dev/test.

### Personal-use supplied-cover policy

The operator explicitly approved this simpler profile instead of connection-pinned fetching and a hardened image-decoder subsystem. The following image-specific limits apply to supplied covers; HLS uses the separately approved ordinary-HTTPS client described above.

- Use Req with normal certificate-chain/hostname verification. Accept HTTPS on port 443, reject credentials and obvious private/local IP literals, and recheck the URL policy on each of at most three manual redirects. Do not add a custom transport or claim DNS-rebinding/actual-peer protection: Req performs ordinary hostname resolution, and hostname destinations may resolve to private addresses. Use operator-approved cover URLs rather than treating this as an arbitrary hostile-URL fetch service.
- Cap accumulated response bodies at 10 MiB. Use finite connection/pool/request/receive timeouts and a nominal 30-second remaining budget sampled between hops; an in-flight hop may overrun that budget. Do not claim a hard total deadline.
- Check image Content-Type and basic JPEG/PNG signatures, terminators and supported dimension bounds. This is not full structural validation, animation detection, decoder-bomb prevention or aggregate-memory isolation. Keep local FFmpeg protocol restrictions and finite processing timeouts when attempting embedding.
- Store covers in checked private owned storage without overwriting existing files. Download/embedding failure remains a separate warning and never invalidates usable audio or consumes an audio retry.
- Document these accepted personal-use limits. Do not add DNS pinning, a custom decoder or a sandbox framework merely to satisfy the superseded stronger cover profile. HLS retains its separately approved ordinary-HTTPS policy and standalone-producer contract.

## Testing strategy and acceptance criteria

Use ExUnit, existing DataCase/ConnCase, Postgres constraint tests, Oban testing helpers, isolated temporary directories, and generated/redistributable short MP3/AAC fixtures. Exercise actual FFmpeg for media integration tests. The HLS client is exercised through `Req.Test`, so no public source and no hostile resolver are contacted. Never commit real signed URLs or library content.

Automated tests must cover every case below. The case IDs are stable acceptance gates; implementation status is summarized after them.

1. **B1 — Acceptance:** HLS and upload acceptance require approved metadata and valid source inputs, reject privileged fields, and commit the intended record/job together or neither. Failed staging/commit leaves no runnable orphan job; best-effort file cleanup touches only owned paths and logs failures.
2. **B2 — Durable serial execution:** Browser/request completion does not stop work; two accepted imports queue and only one acquires/prepares at a time. Queued/retry-wait work is distinguishable from running activity.
3. **B3 — Acquisition:** Supported ended-media HLS fixtures, including unencrypted and ordinary identity AES-128 MPEG-TS, acquire their expected audio. Live, inaccessible, malformed and unsupported inputs, including master/variant playlists in the initial subset, fail clearly. Successful variant acquisition is deferred until that support is explicitly approved. Uploads accept the specified MP3/M4A codec-container pairs, reject mismatches/other formats, and retain staging through request termination and failed attempts.
4. **B4 — Masters:** MP3/AAC outputs use the stated formats, normalize to the stated target within documented fixture tolerances, apply entered title/author and supplied optional tags, preserve supported source metadata/chapters, and avoid unnecessary lossy intermediate/artwork encoding. Verify successful processing, plausible duration, and decodable audio; reject known corrupt output and obvious duration mismatches in fixtures. No claim of original-book completeness is made.
5. **B5 — Covers:** Existing artwork is preserved where practical, and successful supplied artwork replaces it. Download/embedding failure retains usable audio/cover candidates, records a separate warning, and does not consume whole-import retries.
6. **B6 — Storage:** Traversal/symlink/ownership attacks and name collisions cannot overwrite or expose another book. Relative readable paths are reused on retry. Only verified masters can be downloaded by audiobook ID.
7. **B7 — Retry and cleanup:** Ordinary failures exhaust bounded retries and become failed; concurrent manual retries cannot start duplicate active jobs. A rerun after publication verifies/reuses the owned master without reacquisition/encoding. Cleanup failure leaves the audiobook ready and the job successful; upload references clear only after successful deletion/already-absent confirmation. Rare hard-crash intervention is documented, not an automatic-repair guarantee; test the guarded lifecycle actions used by that procedure.
8. **B8 — API contract and request protection:** Exercise the three real AshJsonApi routes: successful 201 creation with a committed job, 200 status, 404 for an unknown ID, successful 200 retry of a failed item, and rejection of a non-failed retry without another job. Cover one ordinary validation error, the explicit response fields, and the absence of unintended routes. The extension's marker/header behavior is part of the approved boundary. After the routes work, test accepted/missing extension markers and the mutation content type. Those backend protection requirements remain unmet while marker enforcement is missing and must not be marked verified from the current tests. Existing action tests remain responsible for transactional acceptance and retry races; do not duplicate that coverage with a large HTTP edge-case matrix.
9. **B9 — Fetch policy:** A playlist, key or segment URL that is not an ordinary HTTPS URL — a non-HTTPS scheme, a URL with credentials, a URL with a port other than 443 or a URL without a hostname — is refused before a request is made, while an ordinary HTTPS URL on any host is accepted. The ordinary certificate and hostname verification of the `Req`/`Mint` stack applies to every request that is made. No address-level, mixed-DNS or rebinding control is claimed or tested. Supplied covers test the personal-use image profile above, including its URL/redirect checks, normal TLS settings, response limits, safe storage and separate warnings.
10. **B10 — Limits and isolation:** Oversize/invalid uploads/images, finite timeouts, nonzero subprocess exits, malformed probe output, secret redaction, and malicious media references fail safely without shell execution or unauthorized reads/fetches. Supplied-cover image checks follow the accepted basic-validation profile above, not exhaustive malformed-image rejection or aggregate decoder-memory isolation.

The approved end-to-end acceptance instructions remain requirements: verify a real completed HLS audiobook and a real supported local upload end-to-end, inspect/play/download the resulting masters, and document observed metadata, chapters when available, normalization, and errors. They are not closed by the partial evidence below, and restating them here is not authorization for a new live run.

For the API, document one executable example for each operation and verify all three against the running backend without changing the extension or saving private URLs. Installed-extension integration is separate; [extension/docs/verification.md](extension/docs/verification.md) records its partial acceptance evidence and remaining live gaps.

Tracked evidence separates distinct observations:

- [backend/docs/web-import-verification.md](backend/docs/web-import-verification.md) records dated form/accessibility/acceptance observations.
- [backend/docs/local-media.md#u14-real-browser-evidence-and-limits](backend/docs/local-media.md#u14-real-browser-evidence-and-limits) records generated/representative upload completion, close/reopen, retry, download, and browser playback as documented there.
- [backend/docs/local-media.md#observed-result-on-the-authorized-recording](backend/docs/local-media.md#observed-result-on-the-authorized-recording) is historical standalone HLS acquisition evidence only.
- [backend/docs/local-media.md#the-hls-import-path](backend/docs/local-media.md#the-hls-import-path) records controlled fixture execution through publication.

Do not combine installed-extension approval, real standalone HLS acquisition, real-source normalization, and controlled full imports into one verified real-source end-to-end HLS run. A real completed HLS import and wider accessibility/browser requirements remain unverified where the linked records say so.

## Boundaries

- **Always:** Honor [initiative boundaries](SPEC.md#boundaries), use shared Ash rules, retain verified usable masters, and test ordinary retry, safe publication, and cleanup-failure behavior.
- **Ask first:** Add an unsupported codec policy, new source-specific logic, extra dependencies/schema beyond this contract, or change acquisition/access/security policy.
- **Never:** Accept arbitrary client paths, expose internal transition actions over HTTP, pass browser sessions to sources, overwrite owned files, publish partial masters, or fetch a URL that the ordinary HTTPS validation refuses.
