# Spec: SoundShelf backend

This spec owns backend responsibilities, invariants, and acceptance criteria under the [shared product and architecture spec](../SPEC.md). It describes intended behavior, not current implementation. Choices marked proposed remain proposals. This spec's organization is pending review and does not authorize implementation. End-to-end import and deployment verification remain outstanding; the testing strategy and open questions below define the pending checks.

## Objective

Let the personal homelab user approve an HLS recording or local audiobook upload, leave the browser, and later download a finished, listening-ready master without manual acquisition or processing. Failed imports remain visible and retryable. The backend owns the workflow after acceptance; the extension is one client, not an execution dependency.

The [shared spec](../SPEC.md#initial-capabilities) defines product scope and processing policies. This spec defines the backend guarantees needed to deliver that outcome. Music, Yoto delivery, and post-import metadata editing remain future work.

## Commands and project context

Run from `backend/`, after the local prerequisites in [README.md](README.md#local-setup):

```sh
mix phx.server
mix test
mix ci
```

These are development/verification commands, not evidence that the acceptance criteria have passed. `mix test` and `mix ci` run database setup; the README owns their effects and setup procedure. [mix.exs](mix.exs) owns command definitions and dependency declarations; [root Mise configuration](../mise.toml) owns tool versions.

Domain/resource code lives in [`lib/sound_shelf/`](lib/sound_shelf/), and web code in [`lib/sound_shelf_web/`](lib/sound_shelf_web/). Tests live in [`test/sound_shelf/`](test/sound_shelf/) and [`test/sound_shelf_web/`](test/sound_shelf_web/), with shared support in [`test/support/`](test/support/). These are source/test boundaries, not a prescribed speculative module tree.

Code style and Ash/LiveView working rules are owned by [AGENTS.md](AGENTS.md), which remains applicable independently of this spec. Follow the existing Ash DSL and formatter conventions; the UUIDv7 declaration used by [the resource](lib/sound_shelf/library/audiobook.ex), for example, is `uuid_v7_primary_key :id`.

## Responsibilities inside one application

Use ordinary modules, not separate services or a dedicated process for every responsibility. Do not add acquisition behaviours, provider registries, a generic processing framework, or a workflow engine.

- **Library:** `SoundShelf.Library` exposes Ash operations for web clients and workers. `Library.Audiobook` owns approved metadata, acquisition inputs, validations, lifecycle, and file references. Business rules and persistent changes go through Ash actions, following [backend working rules](AGENTS.md).
- **Import processing:** an internal Ash action coordinates acquisition, preparation, verification, publication, and cleanup. Long-running media operations run outside database transactions; short persistence actions record activity and lifecycle changes.
- **Durable execution:** one end-to-end Oban worker receives an audiobook ID, invokes the processing action, and translates results into Oban success/failure. It handles attempt information and terminal job failures without duplicating library rules.
- **Technical operations:** HLS acquisition, FFmpeg execution, probing, audiobook preparation, safe storage/publication, and cover downloading/validation return results to the owning actions. Audiobook naming and preparation rules stay with audiobook logic.

Phoenix and Oban share the application container; topology, serial execution, and access policy are owned by the [shared spec](../SPEC.md).

## Resource and persistent invariants

Use `Library.Audiobook`, backed by `audiobooks`, with a UUIDv7 primary key. Do not force audiobook assumptions into a universal `AudioItem` model.

The intended resource holds the [approved metadata](../SPEC.md#initial-audiobook-metadata), acquisition kind and input, lifecycle/activity, import and cover errors, chosen storage directory, master/cover references, and creation/update timestamps. Actual column types, action signatures, and declarations belong to [the resource](lib/sound_shelf/library/audiobook.ex) and [migrations](priv/repo/migrations/). Missing HLS and cover support remains required, not superseded by the current upload-only resource.

- HLS acquisition requires its own playlist URL; the optional source URL is the book's details page.
- Uploads require a durable staged source before execution. Failed uploads retain it for retry; completed uploads may clear the staging reference after cleanup. Persistent constraints must permit that completion cleanup.
- Title, author, acquisition kind, storage directory, identity, lifecycle, and timestamps are required. Storage directories are unique; master references are unique when present.
- A ready audiobook requires a published, verified master. General updates cannot freely change lifecycle or approved metadata. Retry preserves approved metadata and the chosen storage directory.
- There are initially no separate author, series, chapter, cover, file, or import-history tables. Authors and series remain text; chapters remain in the master. Master and cover references belong directly to the audiobook.

Keep audiobook lifetime independent of Oban history. Jobs refer to the audiobook ID through arguments, not a foreign key from the audiobook to an execution record. Manual retries can create further jobs; Oban may prune job history without losing the library item. Do not duplicate Oban's schema or build a separate history system.

## Lifecycle and activity

Use AshStateMachine with its default attribute `state`, not a separate `status` column or a `state_attribute :status` override. The shared spec's three statuses map to these states:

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

All work is within one job, not independently scheduled stages. Audio failures follow the whole-import retry policy in the [shared spec](../SPEC.md#retries-repeat-the-import). Artwork failure keeps the usable audio candidate and any successfully downloaded cover, records a warning, and continues verification without failing or retrying the import.

### HLS acquisition

Prefer FFmpeg's HLS input with stream copying over a custom segment downloader, subject to real-input verification. Audio stream selection and the intermediate container must suit the actual source. Acquisition stream copying does not normalize audio; preparation subsequently decodes and encodes without a lossy intermediate encode.

The acquisition wrapper checks source suitability, including completed recordings. Do not implement a custom downloader unless testing demonstrates a need. The real-input checks are described in [testing strategy](#testing-strategy).

### Safe storage and publication

The [master and processing policies](../SPEC.md#the-master-is-the-finished-file), [metadata/artwork rules](../SPEC.md#initial-audiobook-metadata), and [readable layout](../SPEC.md#readable-local-storage) are defined in the shared spec. The additional implementation guarantees are:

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

Extract shared persistent file records only when a demonstrated requirement justifies them; do not introduce a common parent table just because both models contain audio. [Future scope](../SPEC.md#future-scope) owns future capabilities; [implementation details and deferred scope](../SPEC.md#implementation-details-and-deferred-scope) owns exclusions and the unresolved server-side destination policy. Tailscale access does not approve unrestricted URL fetching.

## Testing strategy

Use the existing ExUnit resource and database test support to check input validation, immutable approved metadata, persisted-state transitions, required references, uniqueness, and database constraints. Resource tests cannot establish that a file was durably staged, verified, or published.

Queue/filesystem/media integration checks cover transactional enqueueing, serial execution, automatic and manual retry, interrupted/killed jobs, publication recovery, and non-blocking artwork failure. Real completed-HLS inputs are needed to establish FFmpeg acquisition, including selected variants and referenced-media access, codec/container handling, metadata/chapters, normalization, and useful failure reporting. Web checks cover browser-independent progress, warnings, errors, retry, and completed-master downloads. Follow the PhoenixTest rule in [AGENTS.md](AGENTS.md) when writing LiveView tests.

Deployment checks cover restricted Tailscale access without a container-port bypass, preserved browser request protections, readable mounted storage, and offsite restic backup configured outside the application.

These checks cover the guarantees and acceptance criteria in this spec. No numerical coverage threshold is introduced. Record results with their environment and limitations; source inspection, fixtures, and successful compilation do not prove real-import or deployment behavior.

## Boundaries

- **Always:** route business rules and persistent changes through Ash actions; preserve approved metadata and retry identity; enforce verified publication before availability; follow [backend instructions](AGENTS.md) and the [shared spec](../SPEC.md).
- **Ask first:** change agreed requirements or architectural boundaries. The allowed-destination policy needs an explicit decision; neither unrestricted nor public-web-only fetching is approved. Ordinary implementation defaults remain delegated as described in the shared spec.
- **Never:** disable Ash authorization without explicit instruction, expose partial/unverified masters, overwrite another audiobook, or let container ports bypass restricted Tailscale access. Do not introduce a deletion workflow, stage-resume recovery, source registry, or generic workflow engine in the initial version.

## Acceptance criteria

These summarize the guarantees above and the linked shared policies; they add no new feature scope.

1. Approved HLS and upload submissions follow the same backend workflow. Acceptance validates inputs, reserves a readable unique directory, and commits the audiobook and job together; an upload is durably staged before the job can run.
2. Lifecycle actions enforce the permitted transitions against persisted state. General updates cannot alter lifecycle or approved metadata, and retry keeps the same audiobook, metadata, and storage directory.
3. Multiple imports can be accepted, but only one import job runs at a time while the web application remains available. Scheduling and activity distinguish waiting, active work, and automatic-retry waiting without implying that stale activity means a live worker.
4. Completed HLS recordings can be acquired; live/unfinished streams are reported unsupported. Masters meet the shared [audiobook](../SPEC.md#audiobook-policy) and [metadata/artwork](../SPEC.md#initial-audiobook-metadata) policies. Cover failures warn without failing the audio import or causing a whole-import retry.
5. A master is available for listening, download, or delivery only after verification and safe publication. Storage prevents traversal and overwrites, resolves collisions, and uses persistent relative references. Interrupted publication recognizes an already valid master.
6. Automatic attempts are bounded; exhaustion produces a visible failed item and manual retry. Retry prevents duplicate active jobs, handles interrupted/killed jobs and leftover files, and repeats the whole import rather than checkpoints. Cleanup failure after successful publication does not repeat acquisition or encoding.
7. Library records survive job-history pruning. Failed upload sources remain available for retry; completion permits staging cleanup. Cover warnings remain visible independently of a ready audio master.
8. After acceptance the browser can close without stopping execution. The web application exposes activity labels, failures, retry, and completed-master downloads, without a second approval screen, percentages, or estimated completion times.
9. Deployment meets the shared [Compose/storage/backup](../SPEC.md#docker-compose-on-the-existing-vm) and [Tailscale/browser-protection](../SPEC.md#tailscale-controls-access) policies; network access does not settle server-side fetch authorization.

## Open questions and verification status

The allowed destinations for server-side HLS and cover requests remain unresolved, including nested playlists, segments, and redirects. Deferral is not permission for unrestricted fetching.

Three automatic attempts is a proposal. Encoder settings, the actual attempt limit, master verification, and temporary-file handling remain implementation defaults to choose and verify against real imports; they do not require another architecture interview.

Integration, real-import, and deployment checks remain outstanding. This spec does not close those gaps or introduce application backup/restore features. Review this reorganization before proceeding to any new implementation plan.
