# Monorepo and project structure

## Direction

Use one Git repository containing the Chrome extension and one Elixir/Phoenix application. Acquisition, Library, Processing, and Yoto are separate Ash domains within the application, rather than separate services.

The extension is in `extension/`, and the Phoenix backend is in `backend/`. The Ash domain structure and resources below are planned.

## Repository layout

```text
<repository>/
  extension/                       # TypeScript/WXT/Svelte project
  backend/                         # One Mix project
    lib/
      audio_to_yoto/
        acquisition.ex             # Ash domain module
        acquisition/               # Requests, source adapters, downloaders
          sources/                 # Service-specific metadata and access
          downloaders/             # HLS and other acquisition mechanisms
        library.ex                 # Ash domain module
        library/                   # Stored audio files and metadata
        processing.ex              # Ash domain module
        processing/                # Transformations and execution records
          profiles/                # Audiobook and future music settings
        yoto.ex                    # Ash domain module
        yoto/                      # Connections, uploads, and playlists
      audio_to_yoto_web/           # Phoenix UI and HTTP endpoints
    priv/
    test/
    mix.exs
  docs/
    project-structure.md
    product-descriptions.md
  mise.toml
```

Start with a regular Mix project, without an Elixir umbrella. Domain boundaries are enforced through module interfaces, not separate deployments.

## Technology and tooling

- The extension retains TypeScript, WXT, Svelte, and pnpm.
- The backend uses Elixir, Phoenix, and Ash. Phoenix provides the web interface and API. Ash models persistent resources and application actions.
- FFmpeg runs as an external process for audio conversion and normalization. Elixir coordinates execution and tracks results.
- Mise manages tool versions and can provide repository-level development and check tasks. Each project retains its own dependency files and build commands.

Oban is the proposed durable job system. Database choice, storage location, and local versus hosted deployment still need to be confirmed.

## Ash domains and resources

Domain modules expose application actions. Ash resources store application data and enforce its rules. Source adapters, downloaders, FFmpeg wrappers, and HTTP clients are ordinary Elixir modules called by those actions.

### Acquisition

Acquisition obtains source audio, including source resolution, authentication, downloading, and local file import. It registers acquired files and metadata in Library.

- `Request` records the source identifier and reference, status, progress, failures, and resulting file references. Actions include request, cancel, and retry.
- An optional `SourceConnection` stores account configuration and secure credential references when a source requires saved authentication.

Use one request resource across sources. Each source adapter handles its service's metadata and access requirements, then delegates to a reusable downloader where useful. Adapters can implement their own acquisition process when a shared downloader does not fit.

### Library

Library owns stored audio and descriptive metadata, independently of source or destination.

- `AudioItem` represents an audiobook or future music item and its descriptive metadata.
- `AudioFile` records a stored file, checksum, measured audio properties, and its relationship to an item or original file.
- An optional `Chapter` records named sections, ordering, and timing relative to a particular file.

Actions include importing files, editing metadata, registering outputs, and removing files. Original and processed files remain separate records. Books and music can share file handling without requiring identical metadata.

### Processing

Processing transforms existing library files and registers its outputs in Library.

- `ProcessingRun` records input and output references, status, failures, and a versioned snapshot of the resolved processing settings.
- An optional `ProcessingProfile` resource supports editable presets later. Start with named profiles defined in code.

Actions include request, cancel, and retry. Audiobook and future music profiles can share execution code while applying different settings. Choose a profile independently of the source's acquisition mechanism.

### Yoto

Yoto owns remote authentication, audio uploads, and playlist management.

- `Connection` records account authorization and secure credential references.
- `Upload` links a library file and its checksum to a reusable remote upload and its status.
- `Playlist` and `PlaylistTrack` represent editable playlist drafts, ordered entries, remote identifiers, and synchronization status.

Actions include connect, upload, refresh, reorder tracks, and publish. Keep local edits separate from confirmed remote state. Yoto accepts prepared library files without requiring acquisition or processing.

## Adding sources

With the original HLS audiobook source, two additional audiobook sources, and two music sources, adapters could be organized as follows. Names other than helsbib are placeholders.

```text
acquisition/
  request.ex
  sources/
    helsbib.ex                     # Original audiobook source, HLS
    audiobook_source_b.ex          # Additional audiobook source, HLS
    audiobook_source_c.ex          # Additional audiobook source, non-HLS
    music_source_a.ex
    music_source_b.ex
  downloaders/
    hls.ex                         # Shared by the two HLS sources
```

Add HTTP, external-tool, or other downloaders when the sources require them. Music sources may reuse existing downloaders or need different mechanisms. Extract shared code when implementations overlap, and avoid a generic plugin system upfront.

All adapters return acquired files and metadata for registration in Library. Acquisition and Processing are separated by purpose, not by tool. FFmpeg may assemble an HLS stream during acquisition and normalize the resulting file during processing.

## Integration and execution

The extension submits an authenticated import request containing the source URL and available metadata. The backend returns a job identifier promptly; processing continues after the popup closes.

An application workflow module coordinates Acquisition, Library, Processing, and Yoto through their public actions. Processing and upload are optional steps, rather than automatic consequences of every acquisition.

Acquisition, processing, and upload are separately retryable stages. Persist their status and output identifiers so a failed upload does not repeat completed processing. Track file checksums to support upload reuse. Ash resources record user-visible requests and results; Oban handles scheduling and execution attempts.

Keep credentials in the backend, except for narrowly scoped source access data that must come from the browser. Do not log source credentials or signed URLs.

Use separate job queues and concurrency limits for acquisition, processing, and uploads. Workers may run separately later without requiring a new repository or application.

## When to split

Extract a library or application only when independent distribution, deployment, or substantially different dependencies justify it. Adding a music source alone does not require a split.
