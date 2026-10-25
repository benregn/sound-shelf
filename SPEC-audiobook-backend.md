# Spec: Audiobook backend

- Module id: `audiobook-backend`
- Status: Approved by the user
- Depends on: none
- Initiative: [SPEC.md](SPEC.md)

## Objective

Accept approved completed-HLS recordings and local audiobook uploads, process them durably without browser involvement, and retain one verified master. Provide the shared contract consumed by the web library and extension without introducing source-specific workflows.

## Tech stack

Use the [approved technology and ownership](docs/architecture.md#application-ownership), [initiative baseline and authorized dependency additions](SPEC.md#tech-stack-and-baseline), and existing upload resource/actions/tests. This spec defines intended backend behavior, not an already implemented end-to-end import.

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

`POST /api/audiobooks` accepts JSON for HLS imports only:

```json
{
  "title": "The Long Book",
  "author": "A. Writer",
  "series": null,
  "source_url": "https://example.com/books/the-long-book",
  "cover_image_url": null,
  "playlist_url": "https://media.example.com/book/playlist.m3u8"
}
```

Missing optional fields and explicit null both mean absent. `playlist_url` is distinct from the source details page. No filename, state, acquisition-kind selector, or filesystem path is accepted. HLS is implied by this operation.

On committed acceptance, return HTTP 202 with JSON:

```json
{
  "data": {
    "audiobook_id": "<uuidv7>",
    "state": "processing",
    "web_path": "/audiobooks/<uuidv7>"
  }
}
```

`web_path` is a same-application relative path. Acceptance means the audiobook and runnable Oban job committed, not that remote access or processing succeeded. Invalid/live/inaccessible sources discovered during acquisition become visible import failures.

API errors use one shape: `{"error":{"code":"validation_failed","message":"Check the import fields.","fields":{"title":["is required"]}}}`. `fields` is optional. Use 400 for malformed JSON, 403 for rejected request origins/protections, 415 for unsupported content type, 422 for invalid input, 503 for temporary acceptance failure, and 500 for unexpected failure. Never return raw exceptions, command output containing credentials, or absolute storage paths.

Creation is not idempotent: a repeated approval may create another library entry. Do not advertise an idempotency key or automatically replay a timed-out request. Clients must distinguish explicit rejection from unknown acceptance and direct the user to the library before submitting again. Manual processing retries are a separate operation on the existing audiobook.

### Browser-request protection

Keep Phoenix CSRF/session protections for web mutations and LiveView connections. The JSON import endpoint must require `Content-Type: application/json` and a non-simple header `X-Sound-Shelf-Client: extension`. Reject supplied origins outside an explicitly configured set of trusted extension origins; do not reflect arbitrary origins or allow wildcard CORS. Preflight must not authorize untrusted websites. If Chrome omits Origin on a privileged extension request, permit only the protected non-simple request shape, never simple cross-site form submissions. Header/origin checks prevent website-triggered requests; they are not credentials or a replacement for the external network boundary.

The configured extension ID/origin and base URL are local configuration, not a public account system. Prove the actual installed Chrome request behavior and test hostile-origin, absent-origin simple-request, and preflight cases.

### Master access

The web application provides `GET /audiobooks/:id/download`. Resolve an existing audiobook's owned master server-side; never accept a path query parameter. Ready items return the stored master with a safe attachment filename and appropriate media type. Unknown IDs return 404; non-ready items return 409; a missing/unreadable ready master produces an actionable unavailable response, not an empty or partial successful download. Do not expose storage roots as a static directory.

## Persistent model and lifecycle

Extend `Library.Audiobook` rather than replacing it. Retain identity, approved metadata, chosen directory, timestamps, and state-machine protections in the [field model](#audiobooks-table). Acquisition kind is `hls` or `upload`.

- HLS requires a playlist URL. Uploads require a durable staged source before execution and retain it through failed attempts for retry. A ready upload may still have a staging reference when [cleanup](#storage-and-publication) fails. Database constraints must support HLS and permit reference clearing after successful completion.
- Ready requires the owned, published, verified master. Approved metadata and the reserved directory are immutable during processing/retry.
- Use application validations and suitable database constraints, including the uniqueness requirements in the field model.

### Audiobooks table

The application initially owns one table, `audiobooks`, in addition to Oban's own tables. Required columns are marked below. Other columns are nullable.

```text
Identity and approved metadata
  id                  uuid primary key, UUIDv7
  title               text, required
  author              text, required
  series              text
  source_url          text
  cover_image_url     text

Acquisition
  acquisition_kind    text, required
  playlist_url        text
  upload_path         text

Lifecycle
  state               text, required
  activity            text
  last_error          text
  cover_error         text

Files
  storage_directory   text, required, unique
  master_path         text, unique when present
  cover_path          text

Timestamps
  inserted_at         timestamp, required
  updated_at          timestamp, required
```

Use `uuid_v7_primary_key :id` for the Ash resource. The state attribute uses an Ash atom type or enum with the allowed values. Its database representation is text.

Use AshStateMachine's default attribute, `state`. No `state_attribute :status` override or separate `status` column is needed. Lifecycle transitions are defined [below](#lifecycle-through-ashstatemachine).

### Relationships

```mermaid
erDiagram
    AUDIOBOOKS ||..o{ OBAN_JOBS : "referenced through job args"

    AUDIOBOOKS {
        uuid id PK
        text title
        text author
        text acquisition_kind
        text state
        text storage_directory UK
        text master_path UK
        text cover_path
    }

    OBAN_JOBS {
        bigint id PK
        text worker
        text queue
        jsonb args
        text state
        integer attempt
        integer max_attempts
    }
```

This diagram shows selected fields. The relationship is logical. Job arguments contain `audiobook_id`. There is no foreign key from the audiobook to an Oban execution record.

Manual retries can create additional jobs over time. Oban may prune execution history without affecting the library. `audiobooks.state` describes the audiobook lifecycle. `oban_jobs.state` independently describes job execution.

There are initially no separate author, series, chapter, cover, file, or import-history tables. Authors and series remain text. Chapters remain in the master file. Master and cover references belong directly to the audiobook.

### Lifecycle through AshStateMachine

```mermaid
stateDiagram-v2
    [*] --> Processing: Approve import
    Processing --> Ready: Publish verified master
    Processing --> Failed: Exhaust automatic attempts
    Failed --> Processing: Request manual retry

    state "processing" as Processing
    state "ready" as Ready
    state "failed" as Failed
```

The transition actions are:

- `mark_ready`, from `processing` to `ready`.
- `mark_failed`, from `processing` to `failed`.
- `retry`, from `failed` to `processing`.

Creation starts in `processing`.

[AshStateMachine](https://hexdocs.pm/ash_state_machine/getting-started-with-ash-state-machine.html) provides action-bound transition rules. Its [atomic transition implementation](https://github.com/ash-project/ash_state_machine/blob/v0.2.13/lib/builtin_changes/transition_state.ex) checks the persisted state. Use atomic transitions for short lifecycle updates rather than relying on a previously loaded record.

Application validations still enforce requirements such as a verified master. The package does not manage FFmpeg, filesystem transactions, or job scheduling. Exclude `state` from general-purpose accepted inputs and change it through dedicated transition actions.

The diagram illustrates these rules rather than defining another lifecycle. Prefer the package's [diagram generator](https://hexdocs.pm/ash_state_machine/Mix.Tasks.AshStateMachine.GenerateFlowCharts.html) for diagrams from implemented transitions where practical. Verify integration through tests, not declared dependency compatibility alone.

### State and activity remain different

Activity values are `acquiring`, `preparing`, and `verifying`; the processing action records them. Oban supplies queued/retry-wait/running execution information. A stale activity value must not imply that a worker is still running. Automatic retries keep the audiobook in `processing`. Activities are not separate jobs or recovery checkpoints. Human-readable labels belong to the [web presentation](SPEC-web-library.md#status-and-actions).

Artwork diagnostics follow the [non-blocking warning policy](#metadata-and-artwork-qualifications), not another lifecycle state.

## Execution and recovery

- Acceptance commits the record and Oban insertion together; failed acceptance leaves no runnable orphan job. Attempt safe cleanup of owned staging/reservations if acceptance fails; log cleanup failures rather than building an orphan-file recovery system.
- One end-to-end job per execution, import queue concurrency one. Proposed ordinary default: three total automatic attempts including the initial attempt. Use Oban's standard retry/recovery facilities. Ordinary processing failures become failed items after exhaustion and expose manual retry.
- Rare hard crashes may leave an audiobook needing manual intervention. Document a short operator procedure to inspect execution, confirm no worker/subprocess is still active, and safely use the existing lifecycle/retry actions. Do not guarantee automatic application-state repair after every interruption or add a custom reconciliation subsystem.
- Manual retry starts another bounded execution on the same audiobook, preserves the [persistent invariants](#persistent-model-and-lifecycle), and prevents duplicate active jobs. An incomplete attempt repeats acquisition/preparation; no segment recovery or stage checkpoints.

Acceptance reserves the readable directory and satisfies the [durable-source invariants](#persistent-model-and-lifecycle) before work becomes runnable; request-scoped temporary uploads are insufficient.

Expired or inaccessible HLS URLs are ordinary import failures; no dedicated URL-refresh workflow is included. Do not build independently scheduled pipeline stages or a separate job-history system; [library identity is independent of Oban history](#relationships).

### Processing flow

```mermaid
flowchart TD
    Start["Start import attempt"]
    Existing{"Existing published<br/>master verifies?"}

    Start --> Existing
    Existing -->|"Yes"| Ready["Mark audiobook ready"]
    Existing -->|"No"| Acquire["Acquire HLS audio<br/>or locate staged upload"]

    Acquire --> Probe["Probe audio and preserve<br/>available metadata and chapters"]
    Probe --> Prepare["Normalize and encode<br/>temporary audiobook master"]
    Prepare --> Artwork["Attempt artwork embedding<br/>without another audio encode"]
    Artwork --> Verify["Verify selected final candidate"]
    Verify --> Publish["Publish master atomically"]
    Publish --> Ready
    Ready --> Cleanup["Attempt best-effort cleanup"]

    Artwork -.->|"Artwork failure"| Warning["Keep audio and downloaded cover<br/>Record cover warning"]
    Warning --> Verify
```

The diagram illustrates the end-to-end execution above, not independently scheduled stages or resumable checkpoints. Its warning branch follows [artwork policy](#metadata-and-artwork-qualifications), cleanup follows [readiness/cleanup rules](#readiness-and-cleanup), and other failures follow the execution rules above. “Existing master” is subject to [owned, verified publication/reuse](#verified-publication-and-reuse), not an arbitrary file.

## Acquisition and preparation

### Source independence

Both clients use the [shared import operations](#ash-domain); no extension-specific workflow or helsbib-specific backend acquisition is required. The server must be able to fetch the playlist and referenced media. Generic HLS support does not imply support for DRM or browser-only source sessions; source-specific behavior needs demonstrated requirements and approval.

### HLS acquisition through FFmpeg

Prefer FFmpeg HLS acquisition through `Acquisition.Hls`, with stream copying, explicit audio-stream selection, and an intermediate container compatible with the source. Do not implement a custom segment downloader unless testing demonstrates a need. The chosen implementation must enforce every [actual-connection fetch/TLS restriction](#security-and-resource-limits); unrestricted FFmpeg defaults are not an acceptable implementation.

Verify the selected media playlist is complete using `EXT-X-ENDLIST`, the [HLS completion marker](https://datatracker.ietf.org/doc/html/rfc8216#section-4.3.3.4). Reject live or unfinished recordings. Handle variant selection deterministically and test it. HLS segment boundaries are not chapter boundaries. Do not add recording schedules, duration controls, or continuous capture.

Representative real inputs must establish completed/variant acquisition, access to referenced media, codec/intermediate compatibility, supported metadata/chapters, useful errors, and enforcement of the fetch/TLS policy for secondary requests.

### Master policy

Source MP3 produces an MP3 master; source AAC produces AAC in M4A. The separate [upload allowlist](#upload-formats) governs local inputs. Report other source codecs as unsupported until actual need justifies a policy; do not silently convert every input to AAC.

Normalize audiobook masters to **-16 LUFS**, without a lossy intermediate encode or another audio encode solely for artwork. Stream copying does not normalize loudness; normalization generally decodes/re-encodes compressed audio even when retaining the codec, so codec preservation is not lossless. Choose straightforward encoder settings and record them with real-import evidence. Do not add a format picker, music policy, dynamic-compression controls, or stereo controls.

### Metadata and artwork qualifications

Entered title and author take precedence over source tags. Apply supplied optional metadata and preserve other supported metadata and available chapters where practical. Probe the audio rather than assuming metadata is in the playlist; document straightforward tag-mapping defaults during implementation. Chapter preservation does not require a chapter editor.

Preserve existing artwork where practical. For a supplied cover URL, download and validate bounded image content, store it beside the master with a local reference on the audiobook, and attempt FFmpeg embedding so artwork travels with the audio. Successfully embedded supplied artwork replaces existing artwork. Use [FFmpeg's MP3 artwork support](https://ffmpeg.org/ffmpeg-formats.html#mp3) and [embedded-cover options](https://ffmpeg.org/ffmpeg-doc.html#Main-options), subject to the no-extra-audio-encode rule in [master policy](#master-policy).

On cover download or embedding failure, retain usable audio, existing artwork where practical, and any successfully downloaded cover; record a separate user-visible warning. Do not fail the audio import, consume whole-import retries, or prevent audio readiness for artwork failure.

### Verification

Check acquisition and processing results, then verify the expected codec/container, nonzero plausible duration relative to the acquired input or playlist where reliable, and decodable audio. Check metadata, available chapters, and normalization with automated fixtures and representative real imports. Detect known corruption and obvious processing truncation; do not promise to prove that the supplied recording contains the entire original audiobook. Publication must use the verified final candidate as specified below.

## Storage and publication

### Readable independent masters

Keep one permanent finished master per audiobook, usable for listening, downloads, and delivery without the application. Do not retain a separate unprocessed archive or listening copy. Create destination-specific conversions only when an actual integration needs them, leaving the master unchanged.

Use sanitized readable author/title names rather than ID-only directories or generic master filenames. The user must be able to browse, copy, and play files directly on disk. Internal IDs remain independent of paths. Keep series in metadata, not initial series folders; do not build a filesystem catalogue.

Reserve the book directory at acceptance, independently of the eventual codec. Distinguish collisions with a suffix without overwriting an existing book. Persist the chosen directory so retries reuse it; store relative references independent of mount paths. The layout is illustrated by:

```text
Author/
  Book title/
    Book title.m4a
    cover.jpg
```

The master extension follows [master policy](#master-policy); the adjacent cover filename/format is illustrative. [Storage-root, symlink, and ownership safeguards](#security-and-resource-limits) govern every file operation.

### Verified publication and reuse

Create temporary masters on the destination filesystem. Apply [verification](#verification) before atomic publication; never expose an unfinished candidate as the master.

A database transition and filesystem rename cannot commit together. If execution runs again, recognize a previously published owned master only after verification and finish the ready update without reacquisition/encoding. A partial or arbitrary existing file is not a completed master. This safe rerun path does not imply automatic reconciliation or universal application-state repair; the [recovery limits](#execution-and-recovery) still apply.

### Readiness and cleanup

Publish the verified master, mark the audiobook ready, then attempt cleanup of owned temporary/source files. Failed uploads retain their durable source for retry. Cleanup is best-effort: log failure, leave the item ready, and return job success without another acquisition/encode. Occasional leftovers are acceptable; do not add a cleanup worker, scheduler, or periodic sweep.

Keep the upload staging reference through `mark_ready`; clear it through a dedicated internal action only after deletion succeeds or the owned file is confirmed absent. If that update fails, log it and retain readiness. The current resource clears staging in `mark_ready`; that baseline behavior does not satisfy this policy and must be adjusted during implementation.

## Security and resource limits

Assets include the stored collection, database, and private homelab services. Trust boundaries include HTTP/LiveView inputs, page-derived URLs/metadata, remote playlists/images/redirects, uploaded media, subprocess output, and derived filesystem paths.

- Permit remote fetching only over HTTPS to publicly routable destinations. Block localhost/private/reserved/link-local/multicast and other non-public IPv4/IPv6 targets, including literals, mapped addresses, mixed DNS answers, and rebinding to forbidden addresses.
- Explicitly enable trusted certificate-chain and hostname verification in the implementation that makes each remote connection, including FFmpeg if it fetches directly. Do not rely on FFmpeg defaults, accept invalid certificates, or disable verification to make a source work.
- Apply the policy to every playlist, selected variant, segment, initialization map, key request, cover request, and redirect target. Reject non-HTTPS protocols, local-file references, URL credentials, and unsafe redirects. A one-time check of the top-level URL is insufficient.
- Enforce restrictions on actual connections, not merely a DNS precheck that FFmpeg later bypasses. If unrestricted FFmpeg fetching cannot meet this contract, use a constrained in-application mechanism or stop for approval of another approach. Do not add an external fetch service or silently weaken the policy.
- Treat `source_url` as metadata, not a page to scrape. Do not add DRM bypass, browser-cookie forwarding, or sign-in automation.
- Run FFmpeg/FFprobe with argument arrays, no interpolated shell commands. Restrict protocols for local-file probing/processing so malicious uploads cannot cause network or arbitrary filesystem reads.
- Require finite configurable upload, image, playlist, redirect, network, and subprocess limits; document chosen defaults during implementation. Reject oversize inputs clearly and stop hung/failed subprocesses without leaving uncontrolled child processes.
- Canonicalize and check paths under configured roots, including symlinks and ownership before deletion/publication. Never overwrite another audiobook or expose staging files.
- Render metadata as escaped text. Bound stored/displayed diagnostics and redact sensitive URLs/query tokens, credentials, and private paths from logs and errors.

## Project structure

Retain the domain/resource and use the [proposed module ownership/layout](docs/architecture.md#proposed-module-layout) for runtime additions.

Use `backend/test/sound_shelf/` for domain/storage/media/worker tests and `backend/test/sound_shelf_web/` for HTTP tests. Keep generated database migrations/snapshots in their existing backend locations. Names describe ownership, not a requirement for a separate process per module.

## Code style

Follow [shared conventions](SPEC.md#code-style), [backend framework rules](backend/AGENTS.md), and [the formatter](backend/.formatter.exs). Respect [persistent versus technical ownership and transaction boundaries](docs/architecture.md#library-owns-business-rules).

Existing trusted-action test style:

```elixir
assert {:ok, book} =
         Library.record_activity(audiobook, %{}, private_arguments: %{activity: :preparing})

assert book.activity == :preparing
assert book.state == :processing
```

## Testing strategy and acceptance criteria

Use the [shared commands and prerequisites](SPEC.md#commands) and [testing policy](SPEC.md#testing-strategy). Backend tests use ExUnit, existing DataCase/ConnCase, Postgres constraint tests, Oban helpers, isolated temporary directories, and generated/redistributable short MP3/AAC fixtures. Exercise actual FFmpeg for media integration tests and verify AshStateMachine integration/guarded transitions. Resolver/transport doubles may simulate hostile DNS/redirects without contacting private services. Never commit real signed URLs or library content.

Automated tests must cover every case below:

1. **B1 — Acceptance:** HLS and upload acceptance require approved metadata and valid source inputs, reject privileged fields, and commit the intended record/job together or neither. Failed staging/commit leaves no runnable orphan job; best-effort file cleanup touches only owned paths and logs failures.
2. **B2 — Durable serial execution:** Browser/request completion does not stop work; two accepted imports queue and only one acquires/prepares at a time. Queued/retry-wait work is distinguishable from running activity.
3. **B3 — Acquisition:** Ended and variant HLS fixtures acquire their expected audio; live, inaccessible, unsupported, and malformed sources fail clearly. Uploads accept the specified MP3/M4A codec-container pairs, reject mismatches/other formats, and retain staging through request termination and failed attempts.
4. **B4 — Masters:** MP3/AAC outputs use the stated formats, normalize to the stated target within documented fixture tolerances, apply entered title/author and supplied optional tags, preserve supported source metadata/chapters, and avoid unnecessary lossy intermediate/artwork encoding. Verify successful processing, plausible duration, and decodable audio; reject known corrupt output and obvious duration mismatches in fixtures. No claim of original-book completeness is made.
5. **B5 — Covers:** Existing artwork is preserved where practical, and successful supplied artwork replaces it. Download/embedding failure retains usable audio/cover candidates, records a separate warning, and does not consume whole-import retries.
6. **B6 — Storage:** Traversal/symlink/ownership attacks and name collisions cannot overwrite or expose another book. Relative readable paths are reused on retry. Only verified masters can be downloaded by audiobook ID.
7. **B7 — Retry and cleanup:** Ordinary failures exhaust bounded retries and become failed; concurrent manual retries cannot start duplicate active jobs. A rerun after publication verifies/reuses the owned master without reacquisition/encoding. Cleanup failure leaves the audiobook ready and the job successful; upload references clear only after successful deletion/already-absent confirmation. Rare hard-crash intervention is documented, not an automatic-repair guarantee; test the guarded lifecycle actions used by that procedure.
8. **B8 — Request protection:** Input/error contracts, content-type/header/origin checks, CORS preflight, unsafe website submissions, and privileged-action isolation behave as specified. Rejected acceptance has no side effects; unknown acceptance is not advertised as safely replayable.
9. **B9 — Fetch policy:** Direct/nested/redirected HTTP, local-file, private-address, IPv6/mapped-address, mixed-DNS, and rebinding targets are blocked at actual connection boundaries. Reject untrusted/expired certificates and hostname mismatches; valid public HTTPS fixtures and allowed secondary requests remain usable.
10. **B10 — Limits and isolation:** Oversize/invalid uploads/images, finite timeouts, nonzero subprocess exits, malformed probe output, secret redaction, and malicious media references fail safely without shell execution or unauthorized reads/fetches.

Also verify a real completed HLS audiobook and a real supported local upload end-to-end, inspect/play/download the resulting masters, and document observed metadata, chapters when available, normalization, and errors. Shared coverage/scope limits are in the [testing policy](SPEC.md#testing-strategy).

## Boundaries

- **Always:** Honor [initiative boundaries](SPEC.md#boundaries), use shared Ash rules, retain verified usable masters, and test ordinary retry, safe publication, and cleanup-failure behavior.
- **Ask first:** Add an unsupported codec policy, new source-specific logic, extra dependencies/schema beyond this contract, or change acquisition/access/security policy.
- **Never:** Accept arbitrary client paths, expose internal transition actions over HTTP, pass browser sessions to sources, overwrite owned files, publish partial masters, or bypass the fetch restrictions.

## Open questions

No product decision remains open. Choose one understandable acquisition/fetch implementation, straightforward encoder/tag defaults, and finite limits; verify them against representative inputs. Use standard Oban facilities and document exceptional manual recovery rather than adding reconciliation. Stop for approval if the required storage, TLS, or fetch safeguards need an architecture or policy change.
