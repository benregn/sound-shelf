# Monorepo and project structure

## Direction

Use one Git repository containing the Chrome extension and one Elixir/Phoenix application. Audio downloading and Yoto playlist management are separate domains within the application, rather than separate services.

The extension is in `extension/`. The backend layout below is planned; backend directory and module names are illustrative.

## Repository layout

```text
<repository>/
  extension/                       # TypeScript/WXT/Svelte project
  backend/                         # One Mix project
    lib/
      audio_tools/
        library/                   # Audio files and descriptive metadata
        downloads/                 # Source acquisition and download jobs
        processing/                # Conversion and processing profiles
        yoto/                      # Yoto API integration and playlists
      audio_tools_web/             # Phoenix UI and HTTP endpoints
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

## Application boundaries

**Library** owns imported audio, descriptive metadata, and output file references. Books and music can share file handling without requiring identical metadata.

**Downloads** acquires audio from a source. HLS is the first source type. Local file imports can enter processing without a download.

**Processing** converts acquired audio using an explicit profile. Audiobook and future music profiles can share execution code while applying different settings.

**Yoto** owns authentication, uploads, playlists, and remote identifiers. It accepts prepared audio without depending on the downloader.

Keep FFmpeg execution and Yoto HTTP calls in ordinary Elixir modules behind application actions. Avoid a generic plugin system until another source requires one.

## Integration and execution

The extension submits an authenticated import request containing the source URL and available metadata. The backend returns a job identifier promptly; processing continues after the popup closes.

Download, processing, and upload are separately retryable stages. Persist their status and output identifiers so a failed upload does not repeat completed processing. Track file checksums to support upload reuse.

Keep credentials in the backend, except for narrowly scoped source access data that must come from the browser. Do not log source credentials or signed URLs.

Use separate job queues and concurrency limits for downloads, FFmpeg work, and uploads. Workers may run separately later without requiring a new repository or application.

## When to split

Extract a library or application only when independent distribution, deployment, or substantially different dependencies justify it. Adding a music source alone does not require a split.
