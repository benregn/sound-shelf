# Spec: Personal audiobook acquisition and preparation

Status: Approved by the user. Planning and implementation of this initiative have not started; an upload-only backend resource and the extraction extension already exist. Approval is not evidence of completed or verified functionality.

## Objective

The broader product goal is to acquire and prepare personal audio and preserve its masters; this initiative covers audiobooks.

For one personal user, remove the manual downloading and processing between finding an audiobook and obtaining a finished, listening-ready master. The current friction includes downloading, loudness normalization, metadata/artwork cleanup, transferring files, and preparing playback. The backend must continue after the browser closes. Retain one readable, independently usable master per audiobook.

Acquisition and preparation provide value without Yoto automation. Creating Yoto playlists and uploading files remain manual. Collection preservation is a requirement; advanced collection management is not the initial goal.

## Documentation ownership

- This spec owns initiative scope, capability boundaries, shared implementation safeguards, and success criteria. It incorporates the confirmed product interview and product scope.
- The capability specs below own intended behavior and acceptance cases. The backend spec owns shared provider contracts; clients must not redefine them.
- [System design](docs/system-design.md) owns architecture, rationale, and agreed later deployment decisions.
- [Backend](backend/README.md) and [extension](extension/README.md) READMEs own setup, use, and check procedures. Code, configuration, and lockfiles own current implementation declarations and versions.
- [Extension extraction spec](extension/SPEC.md) owns the existing extraction workflow. Its [verification record](extension/docs/verification.md) describes historical observations and remaining checks, not completion of this initiative.

## Approved capability map

These are specification boundaries inside one application, not services or a generic module framework.

- `audiobook-backend`: Import acceptance, HLS/upload acquisition, durable execution, preparation, verification, storage, and master access. Depends on no other capability. Spec: [SPEC-audiobook-backend.md](SPEC-audiobook-backend.md).
- `web-library`: Import forms, library, activity, errors, retries, and downloads. Depends on `audiobook-backend`. Spec: [SPEC-web-library.md](SPEC-web-library.md).
- `extension-import`: Review/edit extracted metadata, explicitly approve submission, and confirm acceptance. Depends on `audiobook-backend`. Spec: [SPEC-extension-import.md](SPEC-extension-import.md).

Build order: `audiobook-backend` → `web-library` → `extension-import`. The two clients may be developed independently after the backend contract exists.

## Scope and deferred work

The initial workflows are capture an audiobook URL, approve acquisition/preparation, and return to a stored master that can be exported locally; local-file uploads use the same preparation pipeline. The basic library, activity, errors, retries, and downloads remain in scope. All audiobook sources use the same preparation policy rather than source-specific processing pipelines.

Later work, not deliverables of this initiative:

- Homelab deployment through Docker Compose and restricted Tailscale access, with restic offsite backup. These remain requirements for a later deployment effort; backup operation stays outside the application.
- Additional audiobook sources, with source-specific acquisition only when demonstrated necessary.
- Music, with a separate preservation/preparation policy rather than audiobook defaults.
- Yoto upload and basic playlist management (list, create, update).
- Post-import metadata editing using the existing master, without acquiring/uploading again. No reimport-and-delete workaround or deletion behavior has been agreed.
- Advanced collection management. Audiobookshelf is a possible integration, not planned work.

## Implementation baseline and constraints

- Extend the existing Elixir/Phoenix/Ash application with Postgres and local disk. FFmpeg and FFprobe are external executables. Do not regenerate either project or assume the full design exists.
- Retain AshStateMachine and add Oban for durable jobs and PhoenixTest for LiveView tests. Approval authorizes these required dependencies, not arbitrary dependencies or upgrades.
- Retain WXT, Svelte 5, TypeScript, pnpm, Vitest, and jsdom in `extension/`. Tool versions belong to `mise.toml`; dependency versions belong to each project's lockfile.
- Follow applicable `AGENTS.md` instructions and existing formatter/linter configuration. Persistent business rules belong in Ash actions, not controllers, workers, or service-layer wrappers; technical media/storage operations remain separate.

The backend baseline has an upload-only Ash audiobook resource, guarded lifecycle actions, and database tests. It is not an end-to-end import implementation. The extraction extension captures/copies URLs; approved backend submission is additional work.

## Testing strategy

- Every numbered module acceptance case needs automated coverage; one case may require several tests.
- Use ExUnit/Postgres integration tests, Oban test helpers, isolated temporary storage, real short media fixtures, PhoenixTest, and extension Vitest/jsdom tests as appropriate.
- Also perform real completed-HLS import, local-file upload, web-browser, and installed-Chrome-extension verification. Record observed results without private URLs, session data, or credentials.
- No numerical coverage threshold is required. Passing builds or mocks alone do not establish end-to-end success.
- No deployment, network infrastructure, restic, backup, or restore verification is included in this effort.

Commands and prerequisites are in the component READMEs. Listing a command, an approved requirement, or an existing test is not evidence it has passed for a new implementation.

## Boundaries

### Always do

- Validate external input on the server; preserve browser request protections for both clients.
- Permit server-side remote fetching only over public HTTPS, including every secondary URL and redirect. Block private/local and other non-public destinations for IPv4 and IPv6; explicitly verify TLS certificates and hostnames.
- Publish only verified, usable masters, never unfinished candidates; preserve approved metadata, retry identity, and storage ownership. Verification concerns the supplied recording, not proof that the source contains the entire original book.
- Run relevant tests/checks before commits and report verification gaps honestly. Do not weaken the existing quality gates.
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

The operational assumption is restricted Tailscale access with no application accounts. That deployment prerequisite is not delivered or verified here. Minimal local/build-time backend configuration is included; persistent settings/history remain out of scope.

Only explicit approved backend submission and its minimal configuration/permissions are permitted additions to the extraction workflow. Extension-side media fetching and all other extraction safeguards remain unchanged.

## Success criteria and next steps

All module acceptance cases pass automated tests and the stated real-media/browser checks. An approved import can complete independently of the browser; its verified master is downloadable and readable directly on disk. Ordinary failures remain visible and safely retryable, while rare hard-crash intervention has a documented operator procedure rather than guaranteed automatic repair. Cover and cleanup failures do not invalidate successful audio.

No unresolved product questions remain in the approved specs. Encoder settings, bounded resource-limit values, tag mappings, and the mechanism enforcing secondary-fetch restrictions are implementation details that must be documented and tested, not excuses to relax requirements. If the restrictions cannot be enforced, stop and ask rather than ship unrestricted FFmpeg fetching.

Planning and implementation are separate next steps. They must include the operator recovery procedure and fresh verification evidence; neither is supplied by approval of these documents.
