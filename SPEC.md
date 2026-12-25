# Spec: Personal audiobook acquisition, preparation, and delivery

Status: Approved by the user. This capability map is approved scope; full current-state restructuring and architecture/contract alignment are tracked in [benregn/sound-shelf#246](https://github.com/benregn/sound-shelf/issues/246).

## Objective

The broader product goal is to acquire and prepare personal audio and preserve its masters; this initiative covers audiobooks.

For one personal user, remove the manual downloading and processing between finding an audiobook and obtaining a finished, listening-ready master. The current friction includes downloading, loudness normalization, metadata/artwork cleanup, transferring files, and preparing playback. Retain one readable, independently usable master per audiobook.

Collection preservation is a requirement; advanced collection management is not the initial goal.

The approved Yoto extension adds explicit delivery of short, ready audiobooks to one connected personal Yoto account. It does not change the acquisition/preparation contract or make delivery automatic.

## Approved capability map

These are specification boundaries inside one application, not services or a generic module framework.

- `audiobook-backend`: Import acceptance, HLS/upload acquisition, durable execution, preparation, verification, storage, and master access. Depends on no other capability. Spec: [SPEC-audiobook-backend.md](SPEC-audiobook-backend.md).
- `web-library`: Import forms, library, activity, errors, retries, and downloads. Depends on `audiobook-backend`. Spec: [SPEC-web-library.md](SPEC-web-library.md).
- `chapter-helper`: Find quiet gaps, manually mark resumable chapter starts in a ready chapterless master, write verified chapters into that master, and restore the retained original while its backup remains. Depends on `audiobook-backend`. Spec: [SPEC-chapter-helper.md](SPEC-chapter-helper.md).
- `extension-import`: Review/edit extracted metadata, including an optional extracted cover URL, inside the popup. Explicitly approve submission through the primary Import action and confirm acceptance without automatic navigation. Keep Copy URL as a small secondary action; show no filename or playlist URL. Depends on `audiobook-backend`. Spec: [SPEC-extension-import.md](SPEC-extension-import.md).
- `yoto-connection`: Connect one personal Yoto account, retain encrypted credentials, refresh them safely, and expose safe connection status through a small settings page. Depends on no other capability. Spec: [SPEC-yoto-connection.md](SPEC-yoto-connection.md).
- `yoto-delivery`: Explicitly deliver a ready audiobook to one new MYO playlist, remember its association, and prevent duplicate sends without progress UI. Depends on `audiobook-backend` and `yoto-connection`. Spec: [SPEC-yoto-delivery.md](SPEC-yoto-delivery.md).

The approved import build order was `audiobook-backend` → `web-library` → `extension-import`. The two clients could be developed independently after the backend contract existed. The local `chapter-helper` followed the web library and is independent of the Yoto connection and delivery.

The Yoto v0.1 sequence was `yoto-connection` → `yoto-delivery`, with the existing `audiobook-backend` as delivery's other prerequisite. These are specification boundaries in the same application, not services or separate runtime frameworks. The connection spec owns its consumer contract; it does not depend on the delivery resource. The [Yoto v0.1 verification record](docs/yoto-v0.1-verification.md) is the evidence authority for that completed sequence and its residual gaps; [backend/docs/yoto.md](backend/docs/yoto.md) is the current operations document.

The shipped backend API exposes HLS submission, individual audiobook status, and failed-import retry through AshJsonApi using the existing Ash actions. The extension sends the minimal request marker, but backend enforcement of the approved check is not implemented; the backend spec records that implementation gap. The API does not expose library listing, uploads, metadata updates, deletion, or internal lifecycle actions. The tests in `backend/test/sound_shelf_web/api/` cover those three routes. The [extension submission contract](SPEC-extension-import.md) is the separate client boundary.

## Scope and deferred work

The initial workflows are capture an audiobook URL, approve acquisition/preparation, and return to a stored master that can be exported locally; local-file uploads use the same preparation pipeline. The basic library, activity, errors, retries, and downloads remain in scope. All audiobook sources use the same preparation policy rather than source-specific processing pipelines. The approved Yoto v0.1 extension connects one account and explicitly sends an eligible ready book as one track in one new playlist, subject to the delivery spec's runtime/byte limits. It preserves the master, shows the final association, and uses minimal durable duplicate prevention without a progress display.

Later work, not deliverables of this initiative:

- Deployment and access are outside this initiative's approved scope, even where operational deployment artifacts exist; backup operation stays outside the application.
- Additional audiobook sources, with source-specific acquisition only when demonstrated necessary.
- Music, with a separate preservation/preparation policy rather than audiobook defaults.
- Chapter-aware Yoto delivery of longer books, consuming confirmed chapter boundaries from the master rather than silence-based automatic splitting, and broader playlist management. Single-book addition to an existing playlist is the separate implemented [Yoto append capability](SPEC-yoto-append.md), whose real-provider verification gaps remain recorded there. The longer-book and broader playlist-management items are roadmap milestones, not v0.1 deliverables.
- Post-import metadata editing using the existing master, without acquiring/uploading again. No reimport-and-delete workaround or deletion behavior has been agreed.
- Advanced collection management. Audiobookshelf is a possible integration, not planned.

## Implementation constraints

- Extend the existing Elixir/Phoenix/Ash application with Postgres and local disk. FFmpeg and FFprobe are external executables. Do not regenerate either project.
- Retain AshStateMachine and add Oban for durable jobs and PhoenixTest for LiveView tests. Use AshJsonApi to expose the approved Ash actions through native JSON:API requests, resource responses, and errors rather than a custom plain-JSON adapter. Approval authorizes these required dependencies, including AshJsonApi, not arbitrary dependencies or upgrades.
- Retain WXT, Svelte 5, TypeScript, pnpm, Vitest, and jsdom in `extension/`. Tool selections belong to `devenv.nix`, with exact packages pinned in `devenv.lock`; dependency versions belong to each project's lockfile.
- Follow applicable `AGENTS.md` instructions and existing formatter/linter configuration. Persistent business rules belong in Ash actions, not controllers, workers, or service-layer wrappers; technical media/storage operations remain separate.

## Testing strategy

- Every numbered module acceptance case needs automated coverage; one case may require several tests.
- Use ExUnit/Postgres integration tests, Oban test helpers, isolated temporary storage, real short media fixtures, PhoenixTest, and extension Vitest/jsdom tests as appropriate.
- Also perform real completed-HLS import, local-file upload, web-browser, and installed-Chrome-extension verification. Record observed results without private URLs, session data, or credentials. These remain full-initiative checks; installed-extension submission verification is owned by the extension-import capability and must not be claimed complete by backend API tests.
- No numerical coverage threshold is required. Passing builds or mocks alone do not establish end-to-end success.

## Boundaries

### Always do

- Validate external input through the existing Ash actions and preserve the web interface's existing Phoenix protections. The private LAN/Tailscale boundary is the API's access control; do not build a new authentication or authorization system.
- Apply the [backend HTTPS/TLS policies](SPEC-audiobook-backend.md#security-and-resource-limits) to server-side remote requests: HLS uses its approved ordinary-HTTPS Req policy; supplied covers use the explicitly operator-approved [personal-use Req profile](SPEC-audiobook-backend.md#personal-use-supplied-cover-policy), with its documented limits.
- Publish only verified, usable masters, never unfinished candidates; preserve approved metadata, retry identity, and storage ownership. Verification concerns the supplied recording, not proof that the source contains the entire original book.
- Run relevant tests/checks before commits and report verification gaps honestly. Do not weaken the existing quality gates.
- Follow the [backend execution and publication contract](SPEC-audiobook-backend.md#execution-preparation-and-storage) for queueing, retries, readiness, and cleanup.

### Ask first

- Change product scope, processing policy, access policy, or the public-HTTPS destination restriction.
- Add dependencies, migrations, permissions, or integrations not explicitly required by the approved module specs; change CI configuration or weaken quality gates.
- Add SoundShelf accounts, music, Yoto behavior beyond the approved module specs, deletion, post-import metadata editing, or advanced recovery workflows.

### Never do

- Bypass source authentication/DRM, overwrite another audiobook, expose temporary masters, commit secrets/private session data, or silence failing checks to claim completion.
- Fetch or enqueue an import before user approval, accept client-supplied storage paths, or weaken the existing web interface's CSRF/session protections.
- Add a custom reconciliation subsystem, cleanup scheduler, format registry, or idempotency infrastructure for this initial workflow. Do not add services, plugin systems, generic workflow engines, or source-specific acquisition without demonstrated need and approval.

Minimal local/build-time backend configuration is included. Persistent settings/history remain out of scope except for the explicitly approved Yoto connection credentials and per-book delivery association/outcome.

Only explicit approved backend submission and its minimal configuration/permissions are permitted additions to the extraction workflow. Extension-side media fetching and all other extraction safeguards remain unchanged.

## Success criteria

All module acceptance cases pass automated tests and the stated real-media/browser checks. An approved import can complete independently of the browser; its verified master is downloadable and readable directly on disk. Ordinary failures remain visible and safely retryable, while rare hard-crash intervention has a documented operator procedure rather than guaranteed automatic repair. Cover and cleanup failures do not invalidate successful audio.

If required storage, TLS, or fetch safeguards need an architecture or policy change, stop for approval.
