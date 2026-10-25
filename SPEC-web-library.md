# Spec: Web audiobook library

- Module id: `web-library`
- Status: Approved by the user
- Depends on: `audiobook-backend`
- Initiative: [SPEC.md](SPEC.md)

## Objective

Provide a personal browser interface for approving HLS/upload imports and returning later to see progress, errors, retries, and finished-master downloads. It is the progress/completion interface for both web-originated and extension-originated imports, not a second approval step for the extension.

## Tech stack and provider boundary

Use the existing LiveView, HEEx, components, and asset conventions under the [approved architecture](docs/architecture.md#application-ownership). Follow [backend testing instructions](backend/AGENTS.md) and the [authorized PhoenixTest addition](SPEC.md#tech-stack-and-baseline); do not introduce a second frontend framework.

Consume the domain operations and master route defined in [the backend spec](SPEC-audiobook-backend.md#provider-contracts). LiveViews call `SoundShelf.Library`, not direct database writes or duplicated workflow rules. The backend owns staging, acceptance, state transitions, queue truth, fetch policy, and download authorization/path resolution.

## Features and routes

- `/imports/new`: HLS or single local-file import form. Let the user review/edit the [backend approval fields](SPEC-audiobook-backend.md#ash-domain), with a distinct HLS playlist input. Upload guidance and file-picker restrictions consume the [backend-owned upload allowlist](SPEC-audiobook-backend.md#upload-formats); server-side content validation remains authoritative.
- `/audiobooks`: Paginated library consuming the backend's [bounded newest-first ordering](SPEC-audiobook-backend.md#ash-domain), showing title/author and truthful [lifecycle/execution status](SPEC-audiobook-backend.md#persistent-model-and-lifecycle). Preserve access to previous imports without an advanced search/catalogue feature.
- `/audiobooks/:id`: Approved metadata, current status/activity, actionable audio error, separate cover warning, failed-item retry, and ready-item download.
- Download actions consume the [backend-owned master route](SPEC-audiobook-backend.md#master-access), not view-specific path handling.

### Approval and asynchronous work

Submission is explicit. Selecting a file or entering a playlist does not enqueue processing. Upload transfer may stage bytes before final approval, but no import starts until approval. Discard abandoned staging on a best-effort basis without a cleanup subsystem; occasional leftover owned files are acceptable. A rejected form retains editable metadata and identifies invalid fields; the upload control clearly indicates if the file must be selected again.

Disable the submit action while acceptance is pending, for both HLS and uploads. After committed acceptance, navigate to the new audiobook. The browser can close without stopping the backend. Reopening the library finds the import. If acceptance is uncertain, say so and tell the user to check the library before submitting again. Never automatically resubmit under the [backend acceptance semantics](SPEC-audiobook-backend.md#extension-http-boundary); respect the [initiative's infrastructure exclusions](SPEC.md#boundaries).

The form must enforce [final approval validation](SPEC-audiobook-backend.md#ash-domain), even when extraction can tolerate missing metadata. Editing availability follows [initiative scope](SPEC.md#initial-scope-and-deferred-capabilities).

### Status and actions

Show labels rather than percentages or estimated completion times: waiting in queue, acquiring audio, preparing master, verifying master, waiting for automatic retry, ready, and failed. These consume the [backend lifecycle/activity/job distinctions](SPEC-audiobook-backend.md#state-and-activity-remain-different); they are presentation labels, not new persistent states or recovery checkpoints.

Refresh status without requiring a manual page reload. Choose a simple LiveView update mechanism; reconnect/reload uses backend data rather than cached activity. A stale activity value must never claim a worker is still running. If no running, queued, or retry-scheduled job remains but the item is still processing, show that it is not currently running and may need operator attention. Do not add a recovery dashboard or reconciliation subsystem.

Only failed items offer manual retry. During retry acceptance prevent repeated activation; show a conflict/error if another execution already started. Retry reuses the same item and approved metadata. Cover warnings do not replace audio success and do not offer whole-import retry on a ready item.

Only ready items offer download. Handle a disappeared/unreadable master as an unavailable file, not a successful download. Unknown audiobook IDs produce a clear not-found response.

### Usability and request protection

Use labeled inputs, keyboard-accessible controls, clear focus/error behavior, and accessible status announcements. Long URLs/titles must remain readable without horizontal page overflow; the core workflow must work in narrow and desktop browser viewports.

Render metadata and diagnostics according to [safe text conventions](SPEC.md#code-style). Preserve the [backend browser-request protections](SPEC-audiobook-backend.md#browser-request-protection) and security headers. The [external access assumption](docs/architecture.md#access-boundary) does not justify disabling them.

## Project structure

Use the [proposed LiveView layout](docs/architecture.md#proposed-module-layout). Share components only where they remove demonstrated duplication; retain existing component/asset conventions.

Routes belong in `backend/lib/sound_shelf_web/router.ex`. LiveView tests belong under `backend/test/sound_shelf_web/live/`; use existing ConnCase/DataCase support and PhoenixTest. Download-controller behavior is specified/tested in the backend capability.

## Code style

Follow `backend/AGENTS.md`, the Phoenix framework guidance, and the existing HEEx formatter. Keep rendering/form events in LiveViews and business rules in Ash. Prefer existing components over one-off form patterns.

Retain the existing browser-pipeline conventions:

```elixir
plug :protect_from_forgery
plug :put_secure_browser_headers
```

Do not interpolate page input into raw HTML or shell commands, or make a LiveView process responsible for long-running acquisition/encoding.

## Testing strategy and acceptance criteria

Use the [shared commands/prerequisites](SPEC.md#commands) and [testing policy](SPEC.md#testing-strategy). PhoenixTest exercises real Ash/database actions with deterministic Oban execution controls. Mock technical operations only where media is not the concern; backend real-media tests remain mandatory. Browser verification needs the running local application and a supported test import, not just a build.

Automated coverage is required for each case:

1. **W1 — HLS approval:** The form edits/submits approved metadata plus the distinct playlist URL, rejects invalid fields without queuing work, disables repeated submission while pending, and navigates to the accepted item without a second approval. Unknown acceptance directs the user to check the library rather than automatically resubmitting.
2. **W2 — Upload approval:** File-picker/help guidance matches the backend allowlist. Supported files become durable before work is runnable; missing, mismatched, unsupported, and oversize files show actionable errors. File selection alone does not import. Pending/uncertain submission follows the same rules as HLS, and cleanup failure does not create another import.
3. **W3 — Library:** Both client origins appear in the paginated library/detail view. Empty, queued, active, retry-wait, ready, failed, and not-found cases render accurately; reload/reconnect reconstruct status.
4. **W4 — Progress:** Live status changes reach the view without manual reload, and stale activity cannot masquerade as a running worker. A stranded processing item can indicate operator attention without a new recovery workflow. No percentages, ETAs, or independently scheduled UI stages are introduced.
5. **W5 — Retry:** Only failed items can request retry; concurrency/double activation cannot start duplicate active work. Approved metadata and identity remain unchanged, and acceptance errors remain visible.
6. **W6 — Files and covers:** Ready items expose the correct master download; other states do not. Missing masters fail clearly. A ready audiobook with a cover warning or leftover staging files remains usable/downloadable without presenting whole-import failure.
7. **W7 — Safe accessible UI:** Untrusted metadata is escaped; browser protections reject unsafe mutations. Form errors, busy/status feedback, and controls are accessible, with automated markup/interaction assertions and no long-content overflow in the tested layouts.

Also perform real-browser HLS and upload flows, close/reopen the browser during processing, observe live progress and retry/error behavior, download/play a finished master, and check keyboard operation, narrow/desktop layout, console errors, and network failures. Capture evidence under the [shared testing/privacy and scope rules](SPEC.md#testing-strategy).

## Boundaries

- **Always:** Follow [initiative boundaries](SPEC.md#boundaries), share backend actions/validations, keep the web app responsive during jobs, and distinguish audio failures from cover warnings.
- **Ask first:** Add library search/filtering beyond pagination, extra frontend dependencies, metadata editing after acceptance, deletion, accounts, or delivery integrations.
- **Never:** Add a second extension-approval screen, run encoding in request/LiveView processes, expose temporary files, invent progress estimates, or disable CSRF/origin protections.

## Open questions

No unresolved product questions. Exact visual layout and status-update mechanism are implementation choices subject to these usability and correctness requirements.
