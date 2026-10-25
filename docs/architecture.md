# Architecture and rationale

## Status and purpose

This document records agreed architectural ownership, rationale, and tradeoffs. It describes the target implementation, not a claim that the complete system exists. The approved [initiative and capability specs](../SPEC.md#approved-capability-map) define current requirements; deployment and backups remain a separate effort.

The implementation separates audiobook rules, durable execution, and technical media operations. These are ordinary modules inside one application, not separate services or a general module framework. See the [existing baseline](../SPEC.md#tech-stack-and-baseline) before assuming a proposed module or workflow is implemented.

The [backend contracts](../SPEC-audiobook-backend.md#provider-contracts), [execution rules](../SPEC-audiobook-backend.md#execution-and-recovery), and [publication rules](../SPEC-audiobook-backend.md#storage-and-publication) constrain implementation choices. Choose straightforward encoder/tag settings, finite-limit defaults, and an enforceable fetch mechanism within those constraints; technical verification does not require another architecture interview or additional user-facing features.

## Simplicity and tradeoffs

The goal is usable personal software. Keep the system simple. Apply KISS and YAGNI. Add abstractions only for current requirements.

The high-level architecture is sufficient to begin implementation when authorized. Choose ordinary implementation defaults without turning every technical detail into a product decision. Add specialized recovery workflows only when actual use demonstrates a need.

Repeated downloading or processing is acceptable when it avoids more recovery and orchestration code. This tradeoff does not relax [safe retries](../SPEC-audiobook-backend.md#execution-and-recovery) or [master verification and its limits](../SPEC-audiobook-backend.md#verification).

Use ordinary modules inside one application. Do not introduce separate services, a plugin framework, a source registry, or a workflow engine.

[Serial imports](../SPEC-audiobook-backend.md#execution-and-recovery) are an initial simplicity policy, not a measured server capacity limit. Longer waits for batches of books are an accepted tradeoff. Do not add resource allocation or parallel-processing controls initially. The web application remains available while imports run.

The finished-master model avoids maintaining an unprocessed audiobook archive and a separate listening copy. [Master ownership, direct use, and future destination conversions](../SPEC-audiobook-backend.md#storage-and-publication) belong to the backend policy rather than a second storage model here.

## Application ownership

- Phoenix provides the web interface and API.
- Ash models persistent resources and application actions.
- Postgres stores application records and file references.
- Oban runs durable background jobs and handles retries.
- Local disk stores audio files.
- Elixir coordinates external FFmpeg and FFprobe processes.
- The existing Chrome extension retains WXT, Svelte, TypeScript, and pnpm tooling. Its [extraction responsibilities](../extension/SPEC.md#objective) remain distinct from [approved submission](../SPEC-extension-import.md#objective).

The [initiative baseline](../SPEC.md#tech-stack-and-baseline) links authoritative tool/dependency configuration and identifies required additions.

The application has the following internal responsibilities.

- The library owns audio items, metadata, and master-file references.
- Acquisition obtains audio from a URL or an uploaded file.
- Preparation creates and verifies the master under the audiobook or music policy.
- Delivery provides downloads and, when implemented, uploads to external services.

These responsibilities guide code ownership. They do not require separate services or elaborate interfaces. Concrete [capability dependencies and build order](../SPEC.md#approved-capability-map) do not turn these responsibilities into services.

### Application overview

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

This is an ownership overview. The [backend provider contracts](../SPEC-audiobook-backend.md#provider-contracts), [persistent invariants](../SPEC-audiobook-backend.md#persistent-model-and-lifecycle), and [execution/publication rules](../SPEC-audiobook-backend.md#execution-and-recovery) define the detailed behavior. The container grouping reflects the [later deployment direction](#deferred-operations), not completed deployment.

### Library owns business rules

`SoundShelf.Library` exposes the Ash operations used by both web clients and the worker. `Library.Audiobook` defines metadata, acquisition inputs, lifecycle, validations, and actions; the exact operations and input rules belong to the [Ash domain contract](../SPEC-audiobook-backend.md#ash-domain).

Business logic goes through Ash actions, following [the backend instructions](../backend/AGENTS.md). The [persistent invariants and guarded transitions](../SPEC-audiobook-backend.md#persistent-model-and-lifecycle) constrain those actions.

`Library.Actions.ProcessImport` coordinates the complete import through an internal Ash action. Long-running media work happens outside database transactions. Short persistence actions record activity and lifecycle transitions.

`Library.Changes.EnqueueImport` connects import acceptance and manual retry to Oban insertion. Database side effects use Ash action hooks and participate in the same transaction as the corresponding record change.

### The worker owns durable execution

`Workers.ImportAudiobook` receives an audiobook ID.

It invokes the processing action and translates outcomes into Oban success or failure. It handles attempt information and integration with terminal job failures.

The worker does not duplicate library rules. [Attempt/recovery policy](../SPEC-audiobook-backend.md#execution-and-recovery) is defined once in the backend spec.

### Technical modules own external operations

- `Acquisition.Hls` checks source suitability and coordinates HLS acquisition.
- `Audio.Probe` reads codec, duration, metadata, and chapters.
- `Audio.Audiobook` implements audiobook preparation.
- `Audio.FFmpeg` handles external process execution and results.
- `Storage` handles safe paths, staging, working files, and publication.
- `Covers` downloads and validates artwork.

These modules return results. Ash actions own persistent changes. Audiobook-specific naming and processing rules remain in their owning application actions and audiobook preparation module.

No module requires a dedicated process merely because it appears in this layout. Do not add acquisition behaviours, provider registries, or a generic processing framework.

## Proposed module layout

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

The [root structure](../SPEC.md#project-structure) and module-specific [backend](../SPEC-audiobook-backend.md#project-structure), [web](../SPEC-web-library.md#project-structure), and [extension](../SPEC-extension-import.md#project-structure) sections identify tests, configuration, and existing entrypoints.

## Access boundary

Expose the application only through Tailscale. Explicitly restrict access to the approved devices or identity using Tailscale access policy.

Every permitted client has full access to the application. Do not add application accounts, passwords, or roles initially. The web application and API use the same access boundary, including requests from the extension.

Keep [browser request protections](../SPEC-audiobook-backend.md#browser-request-protection). Network access restrictions do not prevent unwanted requests from websites visited on an approved device.

The accepted tradeoff is that any client permitted through the Tailscale boundary has full control. The deployment must enforce that boundary without an alternative unrestricted route.

This is an external operational assumption, not infrastructure delivered or verified by the current specs. It does not relax the [public-HTTPS destination and TLS restrictions](../SPEC-audiobook-backend.md#security-and-resource-limits) on backend media/cover fetching, or the [trusted backend-origin distinction](../SPEC-extension-import.md#configuration-permissions-and-request-safety) for extension requests.

## Deferred operations

These remain deployment decisions for a later effort. Container setup, Tailscale policy configuration, and backup/restore work are not deliverables or acceptance checks of the current implementation specs.

Deploy with Docker Compose on the existing Proxmox-managed VM. The VM also hosts other applications managed with Compose. Do not introduce a new VM or another deployment system for this application.

Run Phoenix and Oban together in one application container. Include FFmpeg in that container so jobs can invoke it directly. Postgres runs separately from the application container. Do not add a separate worker service, message broker, or storage service.

Mount the audio storage directory from the VM into the application container. Masters and covers remain ordinary, readable files accessible on the VM without the application.

Container networking must preserve the [restricted Tailscale access boundary](#access-boundary). Do not expose an alternative unrestricted route through published container ports.

Configure restic offsite backups as part of the later homelab deployment setup. Keeping the collection safe remains a requirement. Backup management belongs to deployment and homelab operations; the application does not schedule backups, manage retention, or provide backup and restore features.

## Future music separation

Music is [planned future scope](../SPEC.md#initial-scope-and-deferred-capabilities), not part of the initial audiobook deliverable.

The resource is named `Audiobook` because its fields and rules describe an audiobook. It does not use a universal `AudioItem` model with audiobook-specific assumptions hidden inside it.

Future music work can reuse:

- FFmpeg execution and probing.
- Safe storage and publication.
- Durable job infrastructure.
- Download and delivery capabilities.

A new music source may need its own acquisition code. Music gets its own domain model when requirements are known. Tracks, albums, and artist relationships do not need to fit audiobook fields. A future music import might produce multiple tracks, but that is not an agreed requirement yet.

Preserve the original encoded audio by default. Do not apply audiobook normalization, dynamic compression, stereo changes, or unnecessary lossy re-encoding to music. Further source and processing requirements will be defined when music work begins. This default preservation policy does not require a configurable processing framework now.

Extract shared persistent file records later only if a demonstrated requirement justifies them. Do not create a common parent table solely because both models contain audio.
