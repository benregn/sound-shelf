# Spec: SoundShelf

This spec owns product intent, scope, success criteria, and shared architecture decisions. The audiobook-import motivation and success criteria were confirmed by the user during the product interview; the architecture and processing policies below were agreed during the architecture discussion. Implementation requires authorization; the decisions below retain their existing approval status.

[The backend spec](backend/SPEC.md) owns backend responsibilities and implementation guarantees. [The extension spec](extension/SPEC.md) owns the existing copy-only extension contract; the intended import integration below is separate work. Requirements are not proof of implementation. [The extension verification record](extension/docs/verification.md) retains observed browser results and remaining gaps; backend validation obligations live in [its testing strategy](backend/SPEC.md#testing-strategy). READMEs own setup and operating procedures; agent instructions own working rules.

## Purpose and user

Build a simple personal audio application to acquire audio, prepare files for listening, and keep master copies. The initial focus is reducing the manual work between finding an audiobook and having a finished, listening-ready master. It runs on the user's homelab, accessible through Tailscale.

The current friction is downloading, processing, preparing, transferring, and preparing playback. Preparation includes loudness normalization, metadata and artwork cleanup, and producing a compatible audio file. The current delivery workflow involves creating a Yoto playlist and uploading files.

Collection management is not the largest source of friction today, but keeping the collection safe is a requirement, not merely a by-product. Retain one finished master in readable local storage, usable independently of the application. Set up offsite backup using restic during homelab deployment; backup operation stays outside the application.

## Initial capabilities

- Accept completed HLS recordings identified by an `.m3u8` playlist URL and approved metadata, through either the extension or the web application.
- Accept local audio uploads for the same audiobook preparation workflow.
- Produce a regular audiobook master suitable for listening, with loudness normalization and preservation of available metadata and chapters. Exact codec, loudness, artwork, and storage policies are in [the master policy](#the-master-is-the-finished-file).
- Provide a basic library with progress, visible failures, retries, and downloads of completed masters.

### Initial success

The user can approve an audiobook import, leave the browser, and later download a finished master without manually downloading or processing the audio. Failed imports remain visible and can be retried. Both local export and retention of a safe master are intended outcomes.

Acquisition and processing are useful on their own. The initial version does not need to automate Yoto delivery to provide enough value for regular use. Yoto playlist creation and uploading remain manual initially; advanced collection management is out of scope.

## Extension: existing capability and intended integration

The existing Bib Grabber extension extracts an HLS URL from helsbib.dk audiobook pages, displays title, author, optional series and a suggested filename, and lets the user copy the URL. It does not download audio. Its approved copy-only requirements are in [the extension spec](extension/SPEC.md), with observed results and gaps in [its verification record](extension/docs/verification.md).

The intended import integration adds metadata review/editing and explicit approval before submission to the backend. The backend then works independently of the browser, with no second approval screen. This future integration is specified under [review and approval](#the-extension-owns-review-and-approval); it is not part of the existing copy-only extension contract or a claim of completed integration.

## Future scope

- Additional audiobook sources use the same audiobook preparation workflow and result in a stored master. Add source-specific acquisition only when required.
- Music may need source-specific acquisition while reusing storage, durable execution, and export capabilities. It has its own future domain model and preservation policy; it must not inherit audiobook processing defaults. Further requirements will be defined when music work begins.
- Yoto delivery includes uploading audio and basic playlist management (list, create, update).
- Post-import metadata editing should use the existing master without reacquisition; it is deferred from the initial version.
- Audiobookshelf integration is a possibility, not planned work.

No deletion workflow has been agreed. See [implementation details and deferred scope](#implementation-details-and-deferred-scope) for unresolved policy and other initial limits.

## Simplicity is a design constraint

The goal is usable personal software. Keep the system simple. Apply KISS and YAGNI. Add abstractions only for current requirements.

The high-level architecture is sufficient to begin implementation when authorized. Choose ordinary implementation defaults without turning every technical detail into a product decision. Add specialized recovery workflows only when actual use demonstrates a need.

Repeated downloading or processing is acceptable when it avoids more recovery and orchestration code. Correctness still requires safe retries and complete, verified masters.

Use ordinary modules inside one application. Do not introduce separate services, a plugin framework, a source registry, or a workflow engine.

## One application owns the workflow

The technology choices below are architectural decisions. Tool and dependency versions belong to repository configuration and project dependency files, not this design.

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

Deploy with Docker Compose on the existing Proxmox-managed VM. The VM also hosts other applications managed with Compose. Do not introduce a new VM or another deployment system for this application.

Run Phoenix and Oban together in one application container. Include FFmpeg in that container so jobs can invoke it directly. Postgres runs separately from the application container. Do not add a separate worker service, message broker, or storage service.

Mount the audio storage directory from the VM into the application container. Masters and covers remain ordinary, readable files accessible on the VM without the application.

Container networking must preserve the restricted Tailscale access boundary. Do not expose an alternative unrestricted route through published container ports.

Configure offsite backups using restic as part of the initial deployment setup. Backup management belongs to deployment and homelab operations. The application does not schedule backups, manage retention, or provide backup and restore features.

## The master is the finished file

The master is the durable copy used for listening and uploading to other services. Keep one permanent master per audio item.

Do not retain a separate unprocessed audiobook archive or a separate listening copy. Remove temporary source files after successfully creating and verifying the master.

Downloads and uploads use the master directly. Create a destination-specific conversion only when an actual integration requires one. Such a conversion must leave the master unchanged.

### Audiobook policy

Normalize audiobook masters to -16 LUFS. Preserve available metadata and chapters. HLS segment boundaries are not chapter boundaries.

For MP3 sources, create an MP3 master. For AAC sources, create an AAC master in an M4A container. Preserve the source codec where practical instead of converting every source to AAC. No initial format picker is needed for these inputs.

Apply normalization and final encoding without lossy intermediate files. Normalization generally requires decoding and re-encoding compressed audio, even when the codec stays the same. Preserving the codec does not make normalization lossless.

Choose straightforward encoder settings during implementation and verify the resulting files. Address other source codecs when actual inputs require them.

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

In the initial version, allow the user to edit these fields only before approving an import. Post-import editing is deferred. Retrying an existing import keeps its approved metadata unchanged.

Later versions should allow editing the existing item's metadata without uploading or acquiring the audio again. Use the stored master for that capability. Do not build the metadata-update workflow in the initial version.

Do not introduce a reimport-and-delete workflow for metadata corrections. No deletion behavior has been agreed.

Do not introduce separate author or book series records.

For HLS imports, the HLS playlist URL is a separate, required acquisition input. The optional source URL records where the book came from and does not replace the playlist URL.

When a cover image URL is supplied, download the image and store it alongside the master file on local disk. Store a reference to the local cover image on the audio item. Also embed the image in the MP3 or M4A master as artwork metadata, so the image travels with the audio file.

Use FFmpeg's existing artwork support. Embedding must not introduce another lossy audio encoding step. See the official documentation for [MP3 artwork](https://ffmpeg.org/ffmpeg-formats.html#mp3) and [embedded cover options](https://ffmpeg.org/ffmpeg-doc.html#Main-options).

Cover downloading and embedding are best-effort. If either fails, show the user a cover-specific error and continue without blocking audio acquisition or preparation. A cover failure must not fail the import or trigger a whole-import retry. Keep a successfully downloaded cover even if embedding fails. The item can become ready once its audio master is successfully created and verified.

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

Allow a bounded number of automatic attempts using Oban's existing retry behavior. Choose the attempt limit during implementation. After those attempts fail, allow a manual retry.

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

The allowed destinations for server-side HLS and cover requests remain deferred. The proposed public-web-only restriction has not been agreed. Deferring the policy does not approve unrestricted URL fetching.

Yoto, additional sources, and music remain future work as described in [future scope](#future-scope). Design their concrete requirements when that work begins.
