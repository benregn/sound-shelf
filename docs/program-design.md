# Backend program design

This document owns backend responsibility boundaries and implementation guarantees under the agreed [system design](system-design.md). It retains proposed implementation choices where noted; it is not an implementation inventory. [Product scope](product-descriptions.md) defines capabilities, and [backend verification](../backend/docs/verification.md) records current implementation limits and remaining checks.

## Responsibilities inside one application

Use ordinary modules, not separate services or a dedicated process for every responsibility. Do not add acquisition behaviours, provider registries, a generic processing framework, or a workflow engine.

- **Library:** `SoundShelf.Library` exposes Ash operations for web clients and workers. `Library.Audiobook` owns approved metadata, acquisition inputs, validations, lifecycle, and file references. Business rules and persistent changes go through Ash actions, following [backend working rules](../backend/AGENTS.md).
- **Import processing:** an internal Ash action coordinates acquisition, preparation, verification, publication, and cleanup. Long-running media operations run outside database transactions; short persistence actions record activity and lifecycle changes.
- **Durable execution:** one end-to-end Oban worker receives an audiobook ID, invokes the processing action, and translates results into Oban success/failure. It handles attempt information and terminal job failures without duplicating library rules.
- **Technical operations:** HLS acquisition, FFmpeg execution, probing, audiobook preparation, safe storage/publication, and cover downloading/validation return results to the owning actions. Audiobook naming and preparation rules stay with audiobook logic.

Phoenix and Oban share the application container; topology, serial execution, and access policy are owned by [system design](system-design.md).

## Resource and persistent invariants

Use `Library.Audiobook`, backed by `audiobooks`, with a UUIDv7 primary key. Do not force audiobook assumptions into a universal `AudioItem` model.

The intended resource holds the [approved metadata](system-design.md#initial-audiobook-metadata), acquisition kind and input, lifecycle/activity, import and cover errors, chosen storage directory, master/cover references, and creation/update timestamps. Actual column types, action signatures, and declarations belong to [the resource](../backend/lib/sound_shelf/library/audiobook.ex) and [migrations](../backend/priv/repo/migrations/). Missing HLS and cover support remains required, not superseded by the current upload-only resource.

- HLS acquisition requires its own playlist URL; the optional source URL is the book's details page.
- Uploads require a durable staged source before execution. Failed uploads retain it for retry; completed uploads may clear the staging reference after cleanup. Persistent constraints must permit that completion cleanup.
- Title, author, acquisition kind, storage directory, identity, lifecycle, and timestamps are required. Storage directories are unique; master references are unique when present.
- A ready audiobook requires a published, verified master. General updates cannot freely change lifecycle or approved metadata. Retry preserves approved metadata and the chosen storage directory.
- There are initially no separate author, series, chapter, cover, file, or import-history tables. Authors and series remain text; chapters remain in the master. Master and cover references belong directly to the audiobook.

Keep audiobook lifetime independent of Oban history. Jobs refer to the audiobook ID through arguments, not a foreign key from the audiobook to an execution record. Manual retries can create further jobs; Oban may prune job history without losing the library item. Do not duplicate Oban's schema or build a separate history system.

## Lifecycle and activity

Use AshStateMachine with its default attribute `state`, not a separate `status` column or a `state_attribute :status` override. The system design's three statuses map to these states:

- Creation starts in `processing`.
- `mark_ready` moves `processing` → `ready` after verified publication.
- `mark_failed` moves `processing` → `failed` after automatic attempts are exhausted.
- `retry` moves `failed` → `processing` for another bounded execution.

Use dedicated atomic transition actions checked against the persisted state rather than a previously loaded record. Exclude `state` from general-purpose accepted inputs. Application validations must still enforce a verified master: AshStateMachine does not manage FFmpeg, filesystem transactions, or job scheduling.

While processing, the interface distinguishes queue waiting, acquisition, preparation, verification, and waiting for an automatic retry. Oban supplies scheduling information; the processing action supplies active-work labels. A stale activity value must not imply a running worker. Automatic retries retain `processing`; activity labels are not pipeline stages or checkpoints. Cover warnings remain independent, including on ready items.

## Acceptance and execution guarantees

1. The client submits the acquisition input and reviewed, approved metadata. The extension receives acceptance confirmation and has no continuing progress/completion responsibility; there is no second approval screen.
2. The backend validates inputs and reserves a readable storage directory.
3. The audiobook change and Oban insertion commit together. Import acceptance and manual retry enqueue through Ash action hooks in the same transaction as the record change.
4. For uploads, durable staging must be complete before the job becomes runnable. Request-scoped temporary files are insufficient.
5. An attempt first recognizes an already published, valid master. Otherwise it acquires audio, probes codec/duration/metadata/chapters, prepares a temporary master, attempts optional artwork, verifies the final candidate, publishes it, marks ready, and cleans up sources.

All work is within one job, not independently scheduled stages. Audio failures follow the whole-import retry policy in [system design](system-design.md#retries-repeat-the-import). Artwork failure keeps the usable audio candidate and any successfully downloaded cover, records a warning, and continues verification without failing or retrying the import.

### HLS acquisition

Prefer FFmpeg's HLS input with stream copying over a custom segment downloader, subject to real-input verification. Audio stream selection and the intermediate container must suit the actual source. Acquisition stream copying does not normalize audio; preparation subsequently decodes and encodes without a lossy intermediate encode.

The acquisition wrapper checks source suitability, including completed recordings. Do not implement a custom downloader unless testing demonstrates a need. The outstanding real-input checks are in [backend verification](../backend/docs/verification.md#remaining-integration-and-real-import-checks).

### Safe storage and publication

The [master and processing policies](system-design.md#the-master-is-the-finished-file), [metadata/artwork rules](system-design.md#initial-audiobook-metadata), and [readable layout](system-design.md#readable-local-storage) are defined in system design. The additional implementation guarantees are:

- Reserve the book directory at acceptance, independently of the eventual codec.
- Sanitize names on the server and prevent traversal outside storage roots.
- Distinguish collisions without overwriting existing books. Persist the chosen directory for retries and use relative references independent of container mount locations.
- Write the temporary master on the destination filesystem; publish atomically only after verification. A cover filename such as `cover.jpg` is illustrative, not a fixed-format requirement.
- Database changes and filesystem renames cannot commit atomically together. Recognize a published valid master after interruption before the ready update. Never overwrite another audiobook's master or expose partial files as usable masters.

### Retries and interruption

One import queue has concurrency one. The proposed default is three automatic attempts, subject to implementation verification; the agreed policy is bounded attempts with the limit chosen during implementation, not an approved fixed count.

Manual retry reuses the audiobook, preserves metadata and storage paths, starts another bounded execution, and prevents duplicate active jobs for that audiobook. Incomplete attempts repeat acquisition and preparation without segment recovery or checkpoints.

Terminal-failure handling must cover interrupted and killed jobs as well as returned errors, so abandoned imports do not remain `processing`. Cleanup failure after publication must not repeat acquisition or encoding: a later execution recognizes the verified master and finishes cleanup.

## Future model boundaries

Music gets its own model and preparation policy when requirements are known. It may reuse FFmpeg/probing, safe storage/publication, durable jobs, and delivery, but tracks/albums/artists need not fit audiobook fields. A music import producing multiple tracks is not yet an agreed requirement.

Extract shared persistent file records only when a demonstrated requirement justifies them; do not introduce a common parent table just because both models contain audio. [Product scope](product-descriptions.md#future-scope) owns future capabilities; [system design](system-design.md#implementation-details-and-deferred-scope) owns exclusions and the unresolved server-side destination policy. Tailscale access does not approve unrestricted URL fetching.
