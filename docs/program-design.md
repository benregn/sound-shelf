# Program design

This document makes the [system design decisions](system-design.md) concrete through proposed modules, database records, and execution flows. It describes the target implementation, not a claim that the complete system exists. [Product descriptions](product-descriptions.md) defines the product scope. The approved [implementation specs](../SPEC.md) cover the backend, web library, and extension submission; deployment and backup work remain outside that effort.

An approved audiobook import becomes a library entry that eventually provides a finished master. The backend continues independently of the browser. The implementation separates audiobook rules, durable execution, and technical media operations.

## Main decisions

- Keep one Phoenix application with Ash, Postgres, Oban, and local storage.
- Name the initial resource `Library.Audiobook` and its table `audiobooks`.
- Use one end-to-end Oban job per import.
- Model the audiobook lifecycle with AshStateMachine.
- Use AshStateMachine's default attribute name, `state`.
- Keep Oban execution state separate from audiobook state.
- Prefer FFmpeg's HLS support over a custom segment downloader, subject to verification against real inputs.
- Keep audiobook processing separate from future music processing.
- Reuse technical capabilities for music without designing its database model now.

## Application overview

```mermaid
flowchart TD
    Extension["Chrome extension<br/>Review and approve import"]
    Web["Phoenix web interface<br/>Import, library, progress and retry"]

    subgraph App["One application container"]
        HTTP["Import controller and LiveViews"]
        Library["SoundShelf.Library<br/>Ash domain"]
        Book["Library.Audiobook<br/>Resource and state machine"]
        Worker["ImportAudiobook<br/>Oban worker"]
        Process["ProcessImport<br/>Internal Ash action"]

        HTTP --> Library
        Library --> Book
        Book -->|"Enqueue approved import"| Worker
        Worker --> Process
        Process -->|"Update through resource actions"| Book
    end

    Extension --> HTTP
    Web --> HTTP

    Book --> DB[("Postgres<br/>audiobooks")]
    Worker --- Jobs[("Postgres<br/>Oban tables")]
    Process --> FFmpeg["FFmpeg and FFprobe"]
    Process --> Disk[("Mounted local storage")]
    FFmpeg --> Disk
```

Phoenix and Oban run in the same container. FFmpeg is installed there. Postgres runs separately.

The later deployment uses Docker Compose on the existing VM, with Tailscale restricting access and restic providing offsite backups. These remain collection-safety/deployment requirements, not current implementation deliverables or verification tasks.

## Module layout and ownership

All paths below are proposed.

```text
backend/lib/
  sound_shelf/
    library.ex
    library/
      audiobook.ex
      actions/
        process_import.ex
      changes/
        enqueue_import.ex

    workers/
      import_audiobook.ex

    acquisition/
      hls.ex

    audio/
      ffmpeg.ex
      probe.ex
      audiobook.ex

    storage.ex
    covers.ex

  sound_shelf_web/
    controllers/
      import_controller.ex
      download_controller.ex
    live/
      import_live/
        new.ex
      library_live/
        index.ex
        show.ex
```

### Library owns business rules

`SoundShelf.Library` exposes the Ash operations used by both web clients and the worker.

`Library.Audiobook` defines metadata, acquisition inputs, lifecycle, validations, and actions. Its operations include:

- Import an HLS recording.
- Import an uploaded audiobook.
- List and retrieve audiobooks.
- Record current activity.
- Mark an audiobook ready or failed.
- Retry a failed import.

General updates cannot freely change `state` or approved metadata. Business logic goes through Ash actions, following [the backend instructions](../backend/AGENTS.md).

`Library.Actions.ProcessImport` coordinates the complete import through an internal Ash action. Long-running media work happens outside database transactions. Short persistence actions record activity and lifecycle transitions.

`Library.Changes.EnqueueImport` connects import acceptance and manual retry to Oban insertion. Database side effects use Ash action hooks and participate in the same transaction as the corresponding record change.

### The worker owns durable execution

`Workers.ImportAudiobook` receives an audiobook ID.

It invokes the processing action and translates outcomes into Oban success or failure. It handles attempt information and integration with terminal job failures.

The worker does not duplicate library rules.

### Technical modules own external operations

- `Acquisition.Hls` checks source suitability and coordinates HLS acquisition.
- `Audio.Probe` reads codec, duration, metadata, and chapters.
- `Audio.Audiobook` implements audiobook preparation.
- `Audio.FFmpeg` handles external process execution and results.
- `Storage` handles safe paths, staging, working files, and publication.
- `Covers` downloads and validates artwork.

These modules return results. Ash actions own persistent changes. Audiobook-specific naming and processing rules remain in their owning application actions and audiobook preparation module.

No module requires a dedicated process merely because it appears in this layout. Do not add acquisition behaviours, provider registries, or a generic processing framework.

## Database model

The application initially owns one table.

### The audiobooks table

Required columns are marked below. Other columns are nullable.

```text
Identity and approved metadata
  id                  uuid primary key, UUIDv7
  title               text, required
  author              text, required
  series              text
  source_url          text
  cover_image_url     text

Acquisition
  acquisition_kind    text, required, hls or upload
  playlist_url        text
  upload_path         text

Lifecycle
  state               text, required, processing or ready or failed
  activity            text, acquiring or preparing or verifying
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

Use AshStateMachine's default attribute, `state`. No `state_attribute :status` override or separate `status` column is needed. The high-level design's processing, ready, and failed statuses correspond to this field.

`source_url` refers to the book details page. `playlist_url` is the separate acquisition input.

Important invariants include:

- HLS imports require a playlist URL.
- Uploads require a durable staged source before execution.
- Failed uploads retain their source for retry.
- Ready uploads may retain their staging reference if cleanup fails. Clear it only after deletion succeeds or the owned file is confirmed already absent, through a separate internal action rather than `mark_ready`.
- Ready audiobooks require a published, verified master.
- Retries preserve approved metadata and the chosen storage directory.

Ash validations express input rules. Database constraints enforce suitable persistent invariants. An upload constraint must allow its staging reference to be cleared after completion.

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

## Lifecycle through AshStateMachine

The audiobook has three persistent states.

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

AshStateMachine 0.2.13 declares an Ash requirement of `~> 3.0 and >= 3.4.66`, which includes the project's locked Ash 3.36.1. This is declared compatibility, not a completed runtime integration test. See the [release metadata](https://hex.pm/api/packages/ash_state_machine/releases/0.2.13).

The package's [diagram generator](https://hexdocs.pm/ash_state_machine/Mix.Tasks.AshStateMachine.GenerateFlowCharts.html) can produce Mermaid diagrams from implemented transition rules. Prefer generated lifecycle diagrams once the resource exists.

### State and activity remain different

While state is `processing`, the interface may show:

- Waiting in queue.
- Acquiring audio.
- Preparing the master.
- Verifying the master.
- Waiting for an automatic retry.

Oban supplies scheduling information. The processing action supplies active-work labels.

A stale activity value must not imply that a worker is still running. Automatic retries keep the audiobook in `processing`. Activity labels do not introduce separate jobs or recovery checkpoints.

Cover errors remain independent warnings. An audiobook can become `ready` with a `cover_error`.

## Import execution

### Acceptance

1. The user reviews metadata in the extension or web form.
2. The client submits the approved acquisition input and metadata.
3. The backend validates the submission.
4. The backend reserves a readable storage directory.
5. The audiobook and its Oban job commit together.

For uploads, the source must reach durable staging before the job becomes runnable. Request-scoped temporary files are insufficient.

Both clients disable submission while acceptance is pending. If the result is uncertain, direct the user to check the library before submitting again; creation is non-idempotent and is not automatically replayed.

The extension receives acceptance confirmation. It does not remain responsible for progress or completion. No second approval screen appears in the web application.

### Processing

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

All steps execute within one Oban job. They are not independently scheduled stages or resumable checkpoints. The diagram shows the successful audio path and the non-blocking artwork failure path. Cleanup failure is also non-blocking: log it, keep the item ready, and return job success. Other processing failures use the retry rules below.

### HLS acquisition through FFmpeg

The preferred candidate is FFmpeg's HLS input support with stream copying for acquisition.

`Acquisition.Hls` wraps that capability. It does not implement its own segment downloader unless testing demonstrates a need.

The exact command remains an implementation detail. Verify the following against real inputs:

- Completed media playlists, including selected variants.
- Access to referenced media.
- Source codecs and compatible intermediate containers.
- Metadata and chapter preservation.
- Useful failure reporting.
- Public-HTTPS restrictions and explicit TLS certificate/hostname verification across every remote connection, including nested playlists, media/key references, and redirects.

The proposed `ffmpeg -i URL -c copy output.mp4` command is only a starting point for investigation, not a safe production command. Audio stream selection and the intermediate container must suit the source, and the actual fetch implementation must enforce the destination and TLS restrictions. Prefer one understandable implementation; ask before changing architecture if FFmpeg cannot satisfy those restrictions.

Stream copying does not normalize loudness. Preparation subsequently decodes and encodes the audiobook master without a lossy intermediate encode.

## Masters, covers, and storage

The durable layout remains:

```text
Author/
  Book title/
    Book title.m4a
    cover.jpg
```

MP3 sources produce MP3 masters. AAC sources produce AAC masters in M4A containers. Initial uploads accept MP3 in `.mp3` files and AAC in MPEG-4/M4A `.m4a` files; validate contents and reuse that list for upload-form guidance. Other formats are unsupported until needed.

Audiobook loudness targets -16 LUFS. Entered title and author take precedence; apply supplied optional metadata and preserve other supported source metadata and available chapters where practical. HLS segment boundaries are not chapter boundaries.

The cover filename and format above are illustrative.

Reserve the book directory at acceptance. Its name does not depend on the eventual audio codec. Path handling must:

- Sanitize names on the server.
- Prevent traversal outside storage roots.
- Distinguish collisions without overwriting existing books.
- Persist the chosen directory for reuse on retries.
- Store relative paths independently of container mount locations.

Preparation writes a temporary master on the destination filesystem. Before publication, check acquisition/processing results, expected codec/container, plausible duration relative to the supplied input, and decodable audio. Verify normalization, metadata, and available chapters with fixtures and representative real imports. Reject known broken output and obvious processing truncation, without claiming to prove the recording contains the entire original audiobook.

A database update and filesystem rename cannot commit atomically together. If execution runs again, recognize an already published, verified owned master and finish the ready update without encoding again. This safe retry behavior does not require an automatic reconciliation system. Never overwrite another audiobook's master.

Preserve existing artwork where practical; successfully embedded supplied artwork replaces it. Cover download and embedding are best-effort. Retain usable audio and any successfully downloaded cover if optional artwork processing fails. A cover error never fails the audio import or triggers a whole-import retry.

Keep one permanent master per audiobook. Publish it, mark the item ready, then attempt cleanup of owned temporary/source files. Cleanup failure leaves the item ready and the Oban job successful. Clear the upload staging reference only after successful deletion or confirmation that the owned file is already absent. Occasional leftover files/references are acceptable; no cleanup scheduler is required. Downloads use the master directly, and future destination-specific conversion must leave it unchanged.

## Retries and interruption handling

One import queue runs with concurrency one. Additional imports wait while the web application remains available.

Use Oban's standard retry/recovery facilities. The proposed default is three total automatic attempts including the initial attempt. Ordinary processing failures become `failed` after exhaustion and expose manual retry.

Manual retry:

- Reuses the audiobook record.
- Preserves metadata and storage paths.
- Starts another bounded execution.
- Prevents duplicate active jobs for the same audiobook.

An incomplete attempt repeats acquisition and preparation. There is no segment recovery or stage checkpoint system.

Rare hard crashes may leave an audiobook `processing` and require manual intervention. Document a short operator procedure to inspect execution, confirm no worker/subprocess is active, and safely use existing lifecycle/retry actions. Do not guarantee automatic application-state repair after every interruption or add custom reconciliation.

Cleanup after readiness is best-effort. Log failure without failing the import or scheduling another download/encode. A later rerun, if one occurs for another reason, verifies and reuses the published master.

## Future music support

The resource is named `Audiobook` because its fields and rules describe an audiobook. It does not use a universal `AudioItem` model with audiobook-specific assumptions hidden inside it.

Future music work can reuse:

- FFmpeg execution and probing.
- Safe storage and publication.
- Durable job infrastructure.
- Download and delivery capabilities.

Music gets its own domain model when requirements are known. Tracks, albums, and artist relationships do not need to fit audiobook fields. A future music import might produce multiple tracks, but that is not an agreed requirement yet.

Music also gets its own preparation policy. Preserve original encoded audio by default. Do not inherit audiobook normalization, dynamic compression, stereo changes, or unnecessary lossy encoding.

Extract shared persistent file records later only if a demonstrated requirement justifies them. Do not create a common parent table solely because both models contain audio.

## Access, fetch policy, and deferred scope

Expose the web application and API only through the restricted Tailscale boundary. Do not add application accounts or roles initially. Preserve browser request protections for both clients. Container port publication must not bypass Tailscale restrictions.

HLS and cover fetching may reach only public HTTPS destinations. Block private/local and other non-public IPv4/IPv6 targets at actual connections, including nested playlists, media/initialization/key requests, and redirects. Explicitly verify TLS certificate chains and hostnames in whichever implementation fetches the data; a top-level URL/DNS check or FFmpeg defaults are not sufficient. Tailscale access does not relax this restriction. Keep path validation, no shell interpolation, browser protections, and finite resource limits alongside it.

Implementation still needs real-import verification of FFmpeg acquisition, encoder settings, master verification, and AshStateMachine integration. These technical checks do not require another architecture interview.

Future scope remains unchanged:

- Music.
- Additional source-specific integrations.
- Yoto playlist delivery.
- Post-import metadata editing.

No deletion workflow, progress percentages, source registry, or generic workflow engine is introduced. Audiobookshelf integration remains a possibility rather than planned work.
