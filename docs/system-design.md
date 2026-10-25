# System design decisions

This document records the agreed system design, not a claim that the complete system is implemented. [Product descriptions](product-descriptions.md) defines the product scope. [Program design](program-design.md) describes the proposed modules, database model, state machine, and import execution. The approved [implementation specs](../SPEC.md) cover the backend, web library, and extension submission; deployment and backups remain a separate effort.

## Simplicity is a design constraint

The goal is usable personal software. Keep the system simple. Apply KISS and YAGNI. Add abstractions only for current requirements.

The high-level architecture is sufficient to begin implementation when authorized. Choose ordinary implementation defaults without turning every technical detail into a product decision. Add specialized recovery workflows only when actual use demonstrates a need.

Repeated downloading or processing is acceptable when it avoids more recovery and orchestration code. Correctness still requires safe retries and verified, usable masters. Verify the supplied recording, not that the source contains the entire original book.

Use ordinary modules inside one application. Do not introduce separate services, a plugin framework, a source registry, or a workflow engine.

## One application owns the workflow

Use the technology choices established in [AGENTS.md](../AGENTS.md).

- Phoenix provides the web interface and API.
- Ash models persistent resources and application actions.
- Postgres stores application records and file references.
- Oban runs durable background jobs and handles retries.
- Local disk stores audio files.
- Elixir coordinates external FFmpeg processes.

The application has the following internal responsibilities.

- The library owns audio items, metadata, and master-file references.
- Acquisition obtains audio from a URL or an uploaded file.
- Preparation creates and verifies the master under the audiobook or music policy.
- Delivery provides downloads and, when implemented, uploads to external services.

These responsibilities guide code ownership. They do not require separate services or elaborate interfaces.

## Docker Compose on the existing VM

These remain deployment decisions for a later effort. Container setup, Tailscale policy configuration, and backup/restore work are not deliverables or acceptance checks of the current implementation specs.

Deploy with Docker Compose on the existing Proxmox-managed VM. The VM also hosts other applications managed with Compose. Do not introduce a new VM or another deployment system for this application.

Run Phoenix and Oban together in one application container. Include FFmpeg in that container so jobs can invoke it directly. Postgres runs separately from the application container. Do not add a separate worker service, message broker, or storage service.

Mount the audio storage directory from the VM into the application container. Masters and covers remain ordinary, readable files accessible on the VM without the application.

Container networking must preserve the restricted Tailscale access boundary. Do not expose an alternative unrestricted route through published container ports.

Configure restic offsite backups as part of the later homelab deployment setup. Keeping the collection safe remains a requirement. Backup management belongs to deployment and homelab operations; the application does not schedule backups, manage retention, or provide backup and restore features.

## The master is the finished file

The master is the durable copy used for listening and uploading to other services. Keep one permanent master per audio item.

Do not retain a separate unprocessed audiobook archive or a separate listening copy. Publish the verified master, mark the audiobook ready, then attempt cleanup of owned temporary/source files. Cleanup is best-effort: log failures, leave the item ready, and do not trigger another download/encode. Occasional leftover files are acceptable; no cleanup scheduler is required. Clear an upload's staging reference only after deletion succeeds or the owned file is confirmed already absent.

Downloads and uploads use the master directly. Create a destination-specific conversion only when an actual integration requires one. Such a conversion must leave the master unchanged.

### Audiobook policy

Normalize audiobook masters to -16 LUFS. Preserve available metadata and chapters. HLS segment boundaries are not chapter boundaries.

For MP3 sources, create an MP3 master. For AAC sources, create an AAC master in an M4A container. Preserve the source codec where practical instead of converting every source to AAC. No initial format picker is needed for these inputs.

Apply normalization and final encoding without lossy intermediate files. Normalization generally requires decoding and re-encoding compressed audio, even when the codec stays the same. Preserving the codec does not make normalization lossless.

Choose straightforward encoder settings during implementation and verify the resulting files. Check acquisition/processing results, expected codec/container, plausible duration relative to the supplied input, and decodable audio. Use representative fixtures and real imports to check normalization, tags, and available chapters; do not promise proof of original-book completeness.

Initial uploads accept MP3 in `.mp3` files and AAC in MPEG-4/M4A `.m4a` files. Validate actual contents server-side and use the same supported-format list for upload-form guidance. Address other inputs only when actual use requires them.

### Music policy

Preserve the original encoded audio by default. Do not apply audiobook normalization, dynamic compression, stereo changes, or unnecessary lossy re-encoding to music.

Music remains future scope. Its default preservation policy does not require a configurable processing framework now.

## Readable local storage

Folders and filenames must be readable and usable without the application. The user can browse the stored library and copy or play masters directly from disk.

Use readable author and book title information rather than ID-only directories and generic master filenames. Keep the optional cover image alongside its master. Internal database IDs can remain independent of the readable paths.

For audiobooks, use `Author/Book title/Book title.m4a` or `Author/Book title/Book title.mp3`, according to the master format. Store the cover image in the same book directory. Keep series information in metadata without introducing series folders initially.

When a new import's folder name already exists, add a distinguishing suffix to the book directory. Never overwrite an existing book. Store the chosen path on the library item so retries reuse that path rather than create additional folders.

Filesystem usability does not require building a separate filesystem catalogue.

## Initial audiobook metadata

Store the following metadata directly on the audio item. Use the same fields for imports through the extension and the web application.

- Title is required.
- Author is required text.
- Book series is optional text.
- Cover image URL is optional.
- Source URL is optional and refers to the book details page, such as its page on the library website.

In the initial version, allow the user to edit these fields only before approving an import. Entered title and author take precedence over source tags; apply supplied optional metadata and preserve other supported tags and available chapters where practical. Document straightforward tag-mapping defaults during implementation. Post-import editing is deferred. Retrying an existing import keeps its approved metadata unchanged.

Later versions should allow editing the existing item's metadata without uploading or acquiring the audio again. Use the stored master for that capability. Do not build the metadata-update workflow in the initial version.

Do not introduce a reimport-and-delete workflow for metadata corrections. No deletion behavior has been agreed.

Do not introduce separate author or book series records.

For HLS imports, the HLS playlist URL is a separate, required acquisition input. The optional source URL records where the book came from and does not replace the playlist URL.

When a cover image URL is supplied, download the image and store it alongside the master file on local disk. Store a reference to the local cover image on the audio item. Also embed the image in the MP3 or M4A master as artwork metadata, so the image travels with the audio file.

Use FFmpeg's existing artwork support. Embedding must not introduce another lossy audio encoding step. See the official documentation for [MP3 artwork](https://ffmpeg.org/ffmpeg-formats.html#mp3) and [embedded cover options](https://ffmpeg.org/ffmpeg-doc.html#Main-options).

Preserve existing artwork where practical; successfully embedded supplied artwork replaces it. Cover downloading and embedding are best-effort. If either fails, show the user a cover-specific error and retain usable audio, existing artwork where practical, and any successfully downloaded cover. A cover failure must not fail the import or trigger a whole-import retry. The item can become ready once its audio master is successfully created and verified.

Preserving available chapters does not require a chapter editor.

## HLS imports are independent of the extension

The backend accepts an HLS playlist URL and metadata through a generic import operation. The extension is one client of that operation.

The web application also supports entering an HLS URL and metadata through the same operation. No extension-specific import workflow or helsbib-specific acquisition code is required.

The server must be able to fetch the playlist and its referenced media. Generic HLS support does not imply support for DRM or sources requiring browser-only sessions. Add source-specific behavior only if a demonstrated requirement makes it necessary.

### Only completed recordings are supported

Live-stream recording is out of scope. Import completed HLS recordings and report live or unfinished streams as unsupported. Do not add recording schedules, duration controls, or continuous capture.

HLS playlists can describe ongoing streams. The [HLS specification](https://datatracker.ietf.org/doc/html/rfc8216#section-4.3.3.4) defines the end marker for completed media playlists. Verify completion when inspecting the source rather than assuming every HLS URL describes a finished recording.

### The extension owns review and approval

The extension follows this sequence.

1. Display the URL and metadata extracted from the page.
2. Let the user edit the metadata.
3. Submit the URL and edited metadata after the user approves the import.
4. Confirm whether the backend accepted the import.

No backend import starts before approval. The submitted metadata becomes the library item's initial metadata. There is no second approval screen in the web application.

After acceptance, the backend continues independently of the extension or browser. The web application owns progress, failures, retries, and access to completed masters.

Both clients disable repeated submission while acceptance is pending. Creation is non-idempotent; uncertain acceptance directs the user to check the library before submitting again, without automatic replay or additional idempotency infrastructure.

## One job handles each import

Use one library record per audio item. The record holds metadata, a master-file reference, and a status of processing, ready, or failed. The library item exists independently of job history.

Use one end-to-end Oban job per import. The job acquires the audio, prepares it, verifies the master, and makes the item ready.

An item becomes available for listening, downloading, or delivery only after its master has been successfully created and verified. Failed imports remain visible with an error and a manual retry action.

Oban handles scheduling and retry attempts. Do not build a separate job-history system or independently scheduled pipeline stages.

### Imports run one at a time

Accept multiple imports, but run only one import job at a time. Additional imports wait in the Oban queue. The web application remains available while imports run.

Serial processing is an initial simplicity policy, not a measured server capacity limit. Longer waits for batches of books are an accepted tradeoff. Do not add resource allocation or parallel-processing controls initially.

### Progress uses activity labels

Show the current activity without a completion percentage or estimated finish time. Use labels such as waiting in queue, downloading audio, preparing the master, ready, and failed. Failed items show an error and a retry action.

Activity labels describe the existing job. They do not introduce separate pipeline stages or recovery checkpoints. The audio item's status remains processing, ready, or failed. Waiting and active work must be distinguishable in the interface.

Show cover-specific errors separately, including when the audio item is ready. Do not build progress-estimation code initially.

## Retries repeat the import

Use Oban's standard retry/recovery facilities with a bounded number of attempts. The proposed default is three total automatic attempts including the initial attempt. Ordinary processing failures become failed items after exhaustion and allow manual retry.

Rare hard crashes may leave an item needing manual intervention. Document an operator procedure to confirm no worker/subprocess is active before safely using the existing lifecycle/retry actions. Do not promise automatic application-state repair after every interruption or add a custom reconciliation subsystem.

Retry the whole import from the beginning. Do not initially implement HLS segment recovery, processing checkpoints, or resumable pipeline stages. Repeated acquisition and preparation are an accepted cost of simpler recovery.

Retries reuse the same library item. Partial files must never appear as usable masters. Attempts must handle files left by interruptions safely and recognize an already completed master without processing it again.

Expired or inaccessible HLS URLs appear as ordinary import failures. A dedicated URL-refresh workflow is not part of the initial version.

## Tailscale controls access

Expose the application only through Tailscale. Explicitly restrict access to the approved devices or identity using Tailscale access policy.

Every permitted client has full access to the application. Do not add application accounts, passwords, or roles initially. The web application and API use the same access boundary, including requests from the extension.

Keep browser request protections. Network access restrictions do not prevent unwanted requests from websites visited on an approved device.

The accepted tradeoff is that any client permitted through the Tailscale boundary has full control. The deployment must enforce that boundary without an alternative unrestricted route.

## Implementation details and deferred scope

API responses, encoder settings, retry limits, master verification, and temporary-file handling are implementation details. Choose straightforward defaults and verify them against real imports. They do not require separate architecture interviews or additional user-facing features.

Server-side HLS and cover fetching is restricted to public HTTPS destinations. Block private/local and other non-public IPv4/IPv6 addresses at the actual connection boundary, including nested playlists, segments, initialization maps, keys, and redirects. Explicitly enable trusted certificate-chain and hostname verification in the chosen fetch implementation; do not rely on FFmpeg defaults. A top-level URL/DNS precheck is not sufficient if later requests bypass it. If one simple implementation cannot enforce the policy, ask before changing the architecture or restriction.

Yoto, additional sources, and music remain future work as described in the product scope. Design their concrete requirements when that work begins.
