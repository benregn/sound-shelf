# Spec: Personal audiobook acquisition and preparation

Status: Approved by the user. The import initiative is specified, not implemented end-to-end. The existing application and extraction extension are the baseline described below.

## Objective

For one personal user, remove the manual downloading and processing between finding an audiobook and obtaining a finished, listening-ready master. Approved work continues after the browser closes. Collection preservation is a requirement, not merely a by-product; advanced collection management is not the initial goal.

The immediate friction is downloading, processing, preparing, transferring, and preparing playback. Preparation includes loudness normalization, metadata and artwork cleanup, and producing a compatible audio file. The current delivery workflow involves creating a Yoto playlist and uploading files. Acquisition and preparation provide enough value for regular use without automating that delivery.

This is personal software with no public distribution or backwards compatibility requirement. Prefer clean forward migrations of database and code rather than compatibility machinery; this convention does not authorize unapproved migrations.

## Initial scope and deferred capabilities

Initial success is approving an audiobook import, leaving the browser, and later downloading a finished master without manual downloading or processing. A basic library, truthful progress, errors, retries, and downloads are in scope. The [backend master policy](SPEC-audiobook-backend.md#storage-and-publication) provides both a locally usable listening file and collection preservation, not separate permanent source and listening copies.

The longer-term product can acquire audio, prepare it for listening, and keep master copies of audio beyond audiobooks. The Chrome extension provides the initial source URL capture workflow.

- Yoto playlist creation and uploading remain manual initially. Later Yoto integration is planned, including basic playlist list/create/update management.
- Another audiobook source is planned in the same application, using the shared audiobook processing pipeline and stored-master outcome. Source-specific acquisition needs demonstrated requirements, not an initial source registry.
- Music is planned future work, with its own domain and [preservation policy](docs/architecture.md#future-music-separation), not audiobook defaults.
- Audiobookshelf integration is a possibility, not planned work at present.
- Approved metadata is editable only before acceptance initially. Later editing should use the stored master without uploading or acquiring audio again. Do not build that workflow initially or substitute reimport-and-delete; no deletion behavior has been agreed.
- Advanced collection management, search/filtering beyond the web spec's pagination, and destination integrations are deferred.
- Deployment and backups are outside this implementation effort. [Later operational responsibilities](docs/architecture.md#deferred-operations) remain requirements, without current deployment, backup, or restore acceptance checks.

## Approved capability map

These are specification boundaries inside one application, not services or a general module framework.

- `audiobook-backend`: Import acceptance, acquisition, durable execution, preparation, verification, storage, and master access. Depends on no other capability. [Backend spec](SPEC-audiobook-backend.md).
- `web-library`: Import forms, library, activity, errors, retries, and downloads. Depends on `audiobook-backend`. [Web spec](SPEC-web-library.md).
- `extension-import`: Review/edit extracted metadata, explicitly approve submission, and confirm acceptance. Depends on `audiobook-backend`. [Submission spec](SPEC-extension-import.md).

Build order: `audiobook-backend` → `web-library` → `extension-import`. The clients may be developed independently after the backend contract exists. Provider contracts belong in the backend spec; clients consume them. Existing extraction requirements remain in [extension/SPEC.md](extension/SPEC.md), with only the submission spec's [explicitly approved exception](SPEC-extension-import.md#tech-stack-and-existing-contract).

## Tech stack and baseline

[Architecture and rationale](docs/architecture.md#application-ownership) owns technology choices and responsibility boundaries. Current tool versions belong to [mise.toml](mise.toml); dependency ranges and resolved versions belong to [backend Mix configuration](backend/mix.exs), [backend lockfile](backend/mix.lock), [extension package configuration](extension/package.json), and [extension lockfile](extension/pnpm-lock.yaml).

Add Oban for durable jobs and PhoenixTest for LiveView tests. They are required by the approved specs; that authorization does not extend to arbitrary dependencies or upgrades. Retain the existing extension test tooling.

The backend contains an upload-only Ash audiobook resource, guarded lifecycle actions, and database tests. The extension has working extraction and [documented runtime evidence with limits](extension/docs/verification.md). Extend these baselines; do not regenerate either project or assume the import workflow or all proposed modules are implemented.

## Commands

Run from the repository root. Setup/tests need configured local Postgres; media checks need FFmpeg and FFprobe on PATH. Setup changes the local database and is not read-only. Run development servers in separate terminals.

```sh
# Install managed tools, extension dependencies, and local Git hooks
mise install
pnpm --dir extension install
(cd extension && pnpm exec lefthook install)
# Install backend dependencies and initialize development database/assets
(cd backend && mix setup)
# Development servers
(cd backend && mix phx.server)
pnpm --dir extension dev
# Backend compile, assets, tests, and quality gates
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

For an interactive backend shell, `(cd backend && iex -S mix phx.server)` is the server alternative. The default local Phoenix URL is `http://localhost:4000`, not a deployed-address requirement. Extension commands may instead run from `extension/` without `--dir extension`.

Executable definitions remain in [Mix aliases](backend/mix.exs), [package scripts](extension/package.json), and [Lefthook configuration](lefthook.yml). Hooks may rewrite/stage matching files; installing or executing them is not read-only. `mix ci` covers compile, formatting, tests, Credo, duplicate-code, and architecture/smell checks; do not weaken it. Listing commands is not evidence they passed.

## Project structure

- `backend/lib/sound_shelf/`: Ash rules, workers, acquisition, media operations, and storage; [proposed module ownership/layout](docs/architecture.md#proposed-module-layout).
- `backend/lib/sound_shelf_web/`: Controllers, LiveViews, components, and router.
- `backend/test/`: Backend and web tests; shared support under `test/support/`.
- `backend/priv/repo/migrations/` and `backend/priv/resource_snapshots/`: Persistent schema changes and Ash snapshots.
- `extension/src/entrypoints/`: Existing content/background entrypoints and popup.
- `extension/src/lib/`: Extraction and narrowly scoped submission helpers; colocated `*.test.ts` tests.
- `SPEC.md` and `SPEC-<module-id>.md`: Shared and module requirements. `extension/SPEC.md` owns extraction requirements. `docs/architecture.md` owns rationale, ownership, and later operations.
- Git, Mise, editor settings, Chrome DevTools MCP configuration, and Lefthook configuration stay at the root. Keep each project's dependencies/build configuration inside that project.
- `extension/.wxt/` and `extension/.output/` are generated; production Chrome output is `extension/.output/chrome-mv3`. Do not hand-maintain generated files.
- `scratch/` is ignored local working material, not permanent documentation. Read applicable nested instructions before changes.

## Code style

Follow project instructions and formatter/linter configuration. Elixir uses descriptive modules, snake_case functions, and explicit result tuples. TypeScript remains strict, with explicit nullable/optional values and untrusted text rendered as text. Do not use assertions to hide missing input.

Existing backend test convention:

```elixir
assert {:error, error} = Library.mark_ready(audiobook, %{})
assert %Ash.Error.Invalid{} = error
```

Follow [Ash/framework instructions](backend/AGENTS.md) and [business/technical ownership](docs/architecture.md#application-ownership), rather than moving business rules into controllers, workers, or service wrappers. Module specs retain specialized conventions/examples.

## Testing strategy

- Every B1–B10, W1–W7, and E1–E7 acceptance case needs automated coverage; one case may need several tests. Extraction has its own [acceptance-evidence rule](extension/SPEC.md#testing-strategy).
- Use ExUnit/Postgres integration tests, Oban helpers, isolated temporary storage, short real media fixtures, PhoenixTest as required by backend instructions, and extension Vitest/jsdom tests as appropriate.
- Write failing fixtures/regressions for behavior changes and fixes. Keep fixes bounded to the behavior under test; do not silence checks or remove assertions to get green.
- Perform real completed-HLS and local-upload imports, web-browser flows, and installed-Chrome submission verification as detailed in each module. Builds/mocks alone do not establish end-to-end success. Record results without private URLs, session data, or credentials.
- No numerical coverage target is required. No deployment, infrastructure, backup, or restore verification is included in this effort.

## Boundaries

### Always do

- Require explicit approval and use the [shared backend contracts](SPEC-audiobook-backend.md#provider-contracts) for both clients.
- Enforce [server fetch/TLS/input/subprocess/storage safeguards](SPEC-audiobook-backend.md#security-and-resource-limits); browser reachability does not replace request protection.
- Follow [verification](SPEC-audiobook-backend.md#verification), [safe publication/cleanup](SPEC-audiobook-backend.md#storage-and-publication), and [retry/recovery limits](SPEC-audiobook-backend.md#execution-and-recovery).
- Follow [simplicity constraints](docs/architecture.md#simplicity-and-tradeoffs), run relevant checks before commits, and report verification gaps honestly.

### Ask first

- Change scope, processing/access policy, or the public-HTTPS restriction.
- Add dependencies, migrations, permissions, or integrations not explicitly required by the approved specs; change CI or weaken quality gates.
- Add accounts, music, Yoto automation, deletion, post-import editing, or advanced recovery workflows.
- If required safeguards cannot be enforced, stop and ask before changing architecture or policy; do not ship unrestricted fetching.

### Never do

- Bypass authentication/DRM, overwrite another audiobook, expose unfinished/staging masters, commit secrets/private session data, or claim failing checks passed.
- Fetch/enqueue before approval, accept client-selected filesystem paths, or bypass browser request protections.
- Introduce the prohibited frameworks/services in [architecture](docs/architecture.md#simplicity-and-tradeoffs), the prohibited reconciliation/cleanup/format-registry machinery in the backend contracts, or idempotency infrastructure for this initial workflow.
- Implement deployment, Docker Compose, Tailscale policy configuration, restic, backup, or restore work under this initiative.

## Success criteria

All module acceptance cases pass automated tests and their required real-media/browser checks. An approved import completes independently of the browser and provides a verified downloadable master usable directly on disk. Ordinary failures are visible and retryable within the [backend recovery contract](SPEC-audiobook-backend.md#execution-and-recovery); artwork and cleanup warnings do not invalidate successful audio.

## Open questions and next steps

No unresolved product questions remain. Encoder/tag defaults, finite resource-limit values, and an enforceable fetch mechanism must be documented and tested within the approved backend constraints, not used to relax them. Requirements approval is not implementation or verification; application planning and implementation require separate authorization.
