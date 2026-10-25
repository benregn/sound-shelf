# Spec: Personal audiobook acquisition and preparation

Status: Approved by the user. Planning and implementation have not started.

## Objective

For one personal user, remove the manual downloading and processing between finding an audiobook and obtaining a finished, listening-ready master. The backend continues after the browser closes. Retain one readable, independently usable master per audiobook.

Acquisition and preparation provide value without Yoto automation. Creating Yoto playlists and uploading files remain manual. Collection preservation is a requirement; advanced collection management is not the initial goal.

Sources: [confirmed intent](docs/intent/audiobook-import.md), [product scope](docs/product-descriptions.md), [system decisions](docs/system-design.md), and [program design](docs/program-design.md).

## Approved capability map

The user approved these capability boundaries and dependency direction. Deployment was subsequently excluded at the user's request. These are specification boundaries inside one application, not services or a generic module framework.

- `audiobook-backend`: Import acceptance, HLS/upload acquisition, durable execution, preparation, verification, storage, and master access. Depends on no other capability. Spec: [SPEC-audiobook-backend.md](SPEC-audiobook-backend.md).
- `web-library`: Import forms, library, activity, errors, retries, and downloads. Depends on `audiobook-backend`. Spec: [SPEC-web-library.md](SPEC-web-library.md).
- `extension-import`: Review/edit extracted metadata, explicitly approve submission, and confirm acceptance. Depends on `audiobook-backend`. Spec: [SPEC-extension-import.md](SPEC-extension-import.md).

Build order: `audiobook-backend` → `web-library` → `extension-import`. The two clients may be developed independently after the backend contract exists. Provider contracts belong in the backend spec, not in competing client definitions.

## Tech stack and baseline

- One existing Elixir/Phoenix/Ash application with Postgres and local disk. FFmpeg and FFprobe are external executables.
- Locked backend versions inspected: Ash 3.36.1, AshStateMachine 0.2.13, Phoenix 1.8.15, LiveView 1.2.12.
- Add Oban for durable jobs and PhoenixTest for LiveView tests. These dependencies are required by these specs; approval of the specs authorizes their addition, not arbitrary dependencies or upgrades.
- Retain WXT, Svelte 5, TypeScript, pnpm, Vitest, and jsdom in `extension/`.
- Retain repository-managed tool versions from `mise.toml` and each project's authoritative lockfile.
- Existing code includes an upload-only Ash audiobook resource, guarded lifecycle actions, database tests, and the working extraction extension. Extend that baseline; do not regenerate either project or assume the whole design is implemented.

## Commands

Run from the repository root. Setup/tests need the configured local Postgres database; media verification also needs FFmpeg and FFprobe on PATH. Setup changes the local database and is not a read-only check.

```sh
# Install backend dependencies and initialize the development database/assets
(cd backend && mix setup)
# Development servers, in separate terminals
(cd backend && mix phx.server)
pnpm --dir extension dev
# Backend compile, assets, tests, and existing quality gates
(cd backend && mix compile --warnings-as-errors)
(cd backend && mix assets.build)
(cd backend && mix test)
(cd backend && mix ci)
# Extension checks and production build
pnpm --dir extension check
pnpm --dir extension exec vitest run
pnpm --dir extension build
# External media executables
ffmpeg -version
ffprobe -version
```

`mix ci` currently checks compilation, formatting, tests, Credo, duplicate code, and architecture/smell rules. Do not weaken it. Commands are drawn from repository configuration; listing them is not evidence they have passed.

## Project structure

- `backend/lib/sound_shelf/`: Ash library rules, workers, acquisition, audio operations, and safe storage.
- `backend/lib/sound_shelf_web/`: Explicit import/download controllers, LiveViews, and shared components.
- `backend/test/`: ExUnit database, domain, media, HTTP, and PhoenixTest tests; shared support under `test/support/`.
- `backend/priv/repo/migrations/` and `backend/priv/resource_snapshots/`: Persistent schema changes and Ash snapshots.
- `extension/src/entrypoints/`: Existing content/background entrypoints and popup UI.
- `extension/src/lib/`: Extraction and narrowly scoped submission helpers; colocated `*.test.ts` tests.
- `docs/`: Product/design context and documented runtime verification evidence.
- Root `SPEC.md` and `SPEC-<module-id>.md`: Initiative index and capability requirements. Do not replace the existing extraction spec in `extension/SPEC.md`.

## Code style

Follow each project's instructions and existing formatter/linter configuration. Elixir modules use descriptive names and explicit result tuples. TypeScript remains strict, uses explicit nullable/optional values, and renders untrusted text as text.

Existing backend test style:

```elixir
assert {:error, error} = Library.mark_ready(audiobook, %{})
assert %Ash.Error.Invalid{} = error
```

Business rules belong in Ash actions, not controllers, workers, or service-layer wrappers. Use dedicated state transitions and UUIDv7 resources. Keep technical media/storage operations separate from persistent changes. Read the applicable backend framework skills before implementation.

## Testing strategy

- Every numbered module acceptance case needs automated coverage; one case may require several tests.
- Use ExUnit/Postgres integration tests, Oban test helpers, isolated temporary storage, real short media fixtures, PhoenixTest, and extension Vitest/jsdom tests as appropriate.
- Also perform real completed-HLS import, local-file upload, web-browser, and installed-Chrome-extension verification. Record observed results without private URLs, session data, or credentials.
- No numerical coverage threshold is required. Passing builds or mocks alone do not establish end-to-end success.
- No deployment, network infrastructure, restic, backup, or restore verification is included in this effort.

## Boundaries

### Always do

- Validate external input on the server; preserve browser request protections for both clients.
- Permit server-side remote fetching only over public HTTPS, including every secondary URL and redirect. Block private/local and other non-public destinations for IPv4 and IPv6; explicitly verify TLS certificates and hostnames.
- Publish only verified, usable masters, never unfinished candidates; preserve approved metadata, retry identity, and storage ownership. Verification concerns the supplied recording, not proof that the source contains the entire original book.
- Run relevant tests/checks before commits and report verification gaps honestly.
- Prefer simple ordinary modules, one end-to-end Oban job per import, and one active import at a time. Use standard Oban retry/recovery facilities; allow documented manual intervention after rare hard crashes.
- Mark successfully published audio ready before best-effort cleanup. Cleanup failure must not fail the import or trigger another download/encode; occasional leftover files are acceptable.

### Ask first

- Change product scope, processing policy, access policy, or the public-HTTPS destination restriction.
- Add dependencies, migrations, permissions, or integrations not explicitly required by the approved module specs; change CI configuration or weaken quality gates.
- Add accounts, music, Yoto automation, deletion, post-import metadata editing, or advanced recovery workflows.

### Never do

- Bypass source authentication/DRM, overwrite another audiobook, expose temporary masters, commit secrets/private session data, or silence failing checks to claim completion.
- Fetch or enqueue an import before user approval, accept client-supplied storage paths, or treat Tailscale reachability as sufficient browser-request protection.
- Add a custom reconciliation subsystem, cleanup scheduler, format registry, or idempotency infrastructure for this initial workflow. Do not add services, plugin systems, generic workflow engines, or source-specific acquisition without demonstrated need and approval.
- Implement deployment, Docker Compose, Tailscale policy configuration, restic, backup, or restore work under these specs.

The operational assumption remains that access will be restricted through Tailscale with no application accounts. That deployment prerequisite is not delivered or verified here. Restic remains part of the recorded intent for a later deployment effort, not a current deliverable.

## Success criteria

All module acceptance cases pass automated tests and the stated real-media/browser checks. An approved import can complete independently of the browser; its verified master is downloadable and readable directly on disk. Ordinary failures remain visible and safely retryable, while rare hard-crash intervention has a documented operator procedure rather than guaranteed automatic repair. Cover and cleanup failures do not invalidate successful audio.

## Open questions and next steps

No unresolved product questions remain. Encoder settings, bounded resource-limit values, and the mechanism enforcing secondary-fetch restrictions are implementation details that must be documented and tested, not excuses to relax the requirements. If the required restrictions cannot be enforced, stop and ask rather than ship unrestricted FFmpeg fetching.

The approved public-HTTPS policy replaces the earlier design documents' deferred fetch policy. Only the explicitly approved extension-submission changes supersede the extraction spec's no-network boundary. Minimal local/build-time backend configuration is included; persistent settings/history remain out of scope. Other extraction requirements remain in force.

The older design documents are aligned with the fetch/TLS policy, practical verification, standard retry/manual-recovery limits, and best-effort cleanup. They distinguish this implementation effort from later deployment and backup work while preserving readable storage, collection safety, and offsite backup requirements.

The requirements in this document and its three module specs are approved. Planning and implementation are separate next steps.
