# Spec: Web audiobook library

- Module id: `web-library`
- Status: Approved by the user
- Depends on: `audiobook-backend`
- Initiative: [SPEC.md](SPEC.md)

## Objective

Provide a personal browser interface for approving HLS/upload imports and returning later to see progress, errors, retries, and finished-master downloads. It is the progress/completion interface for both web-originated and extension-originated imports, not a second approval step for the extension.

## Tech stack and provider boundary

Use the existing Phoenix LiveView, HEEx, shared components, and asset stack. Use PhoenixTest for LiveView interaction tests, as required by `backend/AGENTS.md`; add it as a test dependency. Do not introduce a second frontend framework.

Consume the domain operations and master route defined in [the backend spec](SPEC-audiobook-backend.md#provider-contracts). LiveViews call `SoundShelf.Library`, not direct database writes or duplicated workflow rules. The backend owns staging, acceptance, state transitions, queue truth, fetch policy, and download authorization/path resolution.

## Features and routes

- `/imports/new`: HLS or single local-file import form. Let the user review/edit required title and author, optional series, optional source-details URL, and optional cover URL. HLS requires a separate playlist URL. Upload guidance and file-picker restrictions use the [backend-owned MP3/M4A format list](SPEC-audiobook-backend.md#upload-formats); server-side content validation remains authoritative.
- `/audiobooks`: Bounded, newest-first paginated library showing each book's title/author and truthful processing, ready, or failed status. Preserve access to previous imports without an advanced search/catalogue feature.
- `/audiobooks/:id`: Approved metadata, current status/activity, actionable audio error, separate cover warning, failed-item retry, and ready-item download.
- `/audiobooks/:id/download`: Consume the backend-owned ready-master route; do not reimplement file-path handling in the view.

### Approval and asynchronous work

Submission is explicit. Selecting a file or entering a playlist does not enqueue processing. Upload transfer may stage bytes before final approval, but no import starts until approval. Discard abandoned staging on a best-effort basis without a cleanup subsystem; occasional leftover owned files are acceptable. A rejected form retains editable metadata and identifies invalid fields; the upload control clearly indicates if the file must be selected again.

Disable the submit action while acceptance is pending, for both HLS and uploads. After committed acceptance, navigate to the new audiobook. The browser can close without stopping the backend. Reopening the library finds the import. If acceptance is uncertain, say so and tell the user to check the library before submitting again. Never automatically resubmit; creation remains non-idempotent and needs no additional idempotency infrastructure.

Required title/author may not remain blank even though the existing extension extractor tolerates missing metadata. The same final input rules apply to both clients. Users edit approved metadata only before acceptance.

### Status and actions

Show labels rather than percentages or estimated completion times: waiting in queue, acquiring audio, preparing master, verifying master, waiting for automatic retry, ready, and failed. Backend lifecycle remains `processing`, `ready`, or `failed`; queue/activity labels are presentation, not new persistent states or recovery checkpoints.

Refresh status without requiring a manual page reload. Choose a simple LiveView update mechanism; reconnect/reload uses backend data rather than cached activity. A stale activity value must never claim a worker is still running. If no running, queued, or retry-scheduled job remains but the item is still processing, show that it is not currently running and may need operator attention. Do not add a recovery dashboard or reconciliation subsystem.

Only failed items offer manual retry. During retry acceptance prevent repeated activation; show a conflict/error if another execution already started. Retry reuses the same item and approved metadata. Cover warnings do not replace audio success and do not offer whole-import retry on a ready item.

Only ready items offer download. Handle a disappeared/unreadable master as an unavailable file, not a successful download. Unknown audiobook IDs produce a clear not-found response.

### Usability and request protection

Use labeled inputs, keyboard-accessible controls, clear focus/error behavior, and accessible status announcements. Long URLs/titles must remain readable without horizontal page overflow; the core workflow must work in narrow and desktop browser viewports.

Render metadata and diagnostics as escaped text. Preserve Phoenix CSRF, LiveView origin, and security-header protections. No application sign-in/accounts are added; the external restricted-access assumption does not justify disabling browser protections.

## Commands

Run from the repository root, with the configured local Postgres service available:

```sh
(cd backend && mix phx.server)
(cd backend && mix assets.build)
(cd backend && mix test)
(cd backend && mix ci)
```

Use the same backend setup/compile commands documented in [SPEC.md](SPEC.md#commands). Browser verification requires the running local application and a supported test import; a build alone is not sufficient.

## Project structure

Proposed LiveViews under `backend/lib/sound_shelf_web/live/`: `import_live/new.ex`, `library_live/index.ex`, and `library_live/show.ex`. Share components only where they remove demonstrated duplication; retain existing component and asset conventions.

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

Use PhoenixTest with real Ash/database actions and deterministic Oban execution controls. Mock technical operations only where media execution is not the concern; the backend's real-media integration tests remain mandatory.

Automated coverage is required for each case:

1. **W1 — HLS approval:** The form edits/submits approved metadata plus the distinct playlist URL, rejects invalid fields without queuing work, disables repeated submission while pending, and navigates to the accepted item without a second approval. Unknown acceptance directs the user to check the library rather than automatically resubmitting.
2. **W2 — Upload approval:** File-picker/help guidance matches the backend allowlist. Supported files become durable before work is runnable; missing, mismatched, unsupported, and oversize files show actionable errors. File selection alone does not import. Pending/uncertain submission follows the same rules as HLS, and cleanup failure does not create another import.
3. **W3 — Library:** Both client origins appear in the paginated library/detail view. Empty, queued, active, retry-wait, ready, failed, and not-found cases render accurately; reload/reconnect reconstruct status.
4. **W4 — Progress:** Live status changes reach the view without manual reload, and stale activity cannot masquerade as a running worker. A stranded processing item can indicate operator attention without a new recovery workflow. No percentages, ETAs, or independently scheduled UI stages are introduced.
5. **W5 — Retry:** Only failed items can request retry; concurrency/double activation cannot start duplicate active work. Approved metadata and identity remain unchanged, and acceptance errors remain visible.
6. **W6 — Files and covers:** Ready items expose the correct master download; other states do not. Missing masters fail clearly. A ready audiobook with a cover warning or leftover staging files remains usable/downloadable without presenting whole-import failure.
7. **W7 — Safe accessible UI:** Untrusted metadata is escaped; browser protections reject unsafe mutations. Form errors, busy/status feedback, and controls are accessible, with automated markup/interaction assertions and no long-content overflow in the tested layouts.

Also perform real-browser HLS and upload flows, close/reopen the browser during processing, observe live progress and retry/error behavior, download/play a finished master, and check keyboard operation, narrow/desktop layout, console errors, and network failures. Capture secret-free evidence. There is no numerical coverage target or deployment/backup verification.

## Boundaries

- **Always:** Follow [initiative boundaries](SPEC.md#boundaries), share backend actions/validations, keep the web app responsive during jobs, and distinguish audio failures from cover warnings.
- **Ask first:** Add library search/filtering beyond pagination, extra frontend dependencies, metadata editing after acceptance, deletion, accounts, or delivery integrations.
- **Never:** Add a second extension-approval screen, run encoding in request/LiveView processes, expose temporary files, invent progress estimates, or disable CSRF/origin protections.

## Open questions

No unresolved product questions. Exact visual layout and status-update mechanism are implementation choices subject to these usability and correctness requirements.
