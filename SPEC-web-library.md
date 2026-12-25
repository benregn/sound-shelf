# Spec: Web audiobook library

- Module id: `web-library`
- Status: Approved product contract; implemented behavior and verification status are stated separately below
- Depends on: `audiobook-backend`
- Initiative: [SPEC.md](SPEC.md)

## Objective

Provide a personal browser interface for approving HLS/upload imports and returning later to see progress, errors, retries, and finished-master downloads. It is the progress/completion interface for both web-originated and extension-originated imports, not a second approval step for the extension.

## Tech stack and provider boundary

Use the existing Phoenix LiveView, HEEx, shared components, and asset stack, with PhoenixTest for LiveView interaction tests. Do not introduce a second frontend framework.

Consume the domain operations and master route defined in [the backend spec](SPEC-audiobook-backend.md#provider-contracts). LiveViews call `SoundShelf.Library`, not direct database writes or duplicated workflow rules. The backend owns staging, acceptance, state transitions, queue truth, fetch policy, and download authorization/path resolution.

## Features and routes

- `/imports/new`: HLS or single local-file import form. Let the user review/edit required title and author, optional series, optional source-details URL, and optional cover URL. HLS requires a separate playlist URL. Upload guidance and file-picker restrictions use the [backend-owned MP3/M4A format list](SPEC-audiobook-backend.md#upload-formats); server-side content validation remains authoritative.
- `/audiobooks`: Bounded, newest-first paginated library showing each book's title/author and truthful processing, ready, or failed status. Preserve access to previous imports without an advanced search/catalogue feature.
- `/audiobooks/:id`: Approved metadata, current status/activity, actionable audio error, separate cover warning, failed-item retry, ready-item download, and the optional chapter/Yoto controls owned by their own specs.
- `/audiobooks/:id/download`: Consume the backend-owned ready-master route; do not reimplement file-path handling in the view.
- `/audiobooks/:id/preview`: The same owned ready master inline, with single byte ranges for the chapter preview player. It is not a public file store or a JSON API.
- `/audiobooks/:id/chapters`: The chapter-helper page owned by [SPEC-chapter-helper.md](SPEC-chapter-helper.md). This spec does not duplicate its behavior.
- `/settings/yoto` and the detail-page Yoto panel are owned by [SPEC-yoto-connection.md](SPEC-yoto-connection.md), [SPEC-yoto-delivery.md](SPEC-yoto-delivery.md), and [SPEC-yoto-append.md](SPEC-yoto-append.md). They are optional detail-page features, not public JSON routes.

### Approval and asynchronous work

Submission is explicit. Selecting a file or entering a playlist does not enqueue processing. Upload transfer may stage bytes before final approval, but no import starts until approval. Discard abandoned staging on a best-effort basis without a cleanup subsystem; occasional leftover owned files are acceptable. A rejected form retains editable metadata and identifies invalid fields; the upload control clearly indicates if the file must be selected again.

Disable the submit action while acceptance is pending, for both HLS and uploads. After committed acceptance, navigate to the new audiobook. The browser can close without stopping the backend. Reopening the library finds the import. If acceptance is uncertain, say so and tell the user to check the library before submitting again. Never automatically resubmit; creation remains non-idempotent and needs no additional idempotency infrastructure.

Required title/author may not remain blank even though the existing extension extractor tolerates missing metadata. The same final input rules apply to both clients. Users edit approved metadata only before acceptance.

### Status and actions

Show labels rather than percentages or estimated completion times: waiting in queue, working, waiting for automatic retry, ready, failed, and needing attention. Backend lifecycle remains `processing`, `ready`, or `failed`; queue/execution labels are presentation, not new persistent states or recovery checkpoints. The compact library list shows only those execution labels. The detail view may also show the last recorded import milestone, its original UTC recording time, and the earlier milestones that the branch proves. A milestone is evidence that the worker reached that point; it never proves that work is still active in that stage, and a stale milestone must never masquerade as current activity. When no job matches the milestone's persisted execution identity, it is hidden for active work or clearly shown as history in the no-running-work case.

There are two distinct implemented refresh paths:

1. **Detail page** ([`audiobook_live/show.ex`](backend/lib/sound_shelf_web/live/audiobook_live/show.ex)): subscribes to the book-specific topic before reading, handles only broadcasts whose payload audiobook ID matches the displayed book, and then rereads that book and its execution status. While the book is processing, a 2-second poll is the fallback; the same bounded poll mechanism also performs at most three recovery reads after an announcement whose reread failed. A ready or failed book stops ordinary processing polling.
2. **Library list** ([`audiobook_live/index.ex`](backend/lib/sound_shelf_web/live/audiobook_live/index.ex)): subscribes to the shared library topic and refreshes the current Cinder collection page when that topic broadcasts. It also refreshes the current page when its 15-second timer fires. It does not filter announcements by a payload audiobook ID.

Announcements are invalidation hints only; backend rereads are truth. Reconnect/reload uses backend data rather than cached activity. A stale activity value must never claim a worker is still running. If no running, queued, or retry-scheduled job remains but the item is still processing, explicitly show that no import is currently running and that it may need operator attention. Do not add a recovery dashboard or reconciliation subsystem.

While an FFmpeg pass of the executing import decodes, the detail view also shows the pass operation and its live audio position in hours:minutes:seconds. The position is the real measured position of the executing pass — never a percentage, an estimate, or a remaining time — and it belongs to one exact pass of one exact attempt: a finished pass, a new attempt, and a completed or failed import never show a stale position as live. A pass that reports no position, such as an encode that copies attached artwork, shows the status label alone. The position is ephemeral display state: it is not persisted, never part of the API response, and never a raw FFmpeg line, path, or diagnostic.

Only failed items offer manual retry. During retry acceptance prevent repeated activation; show a conflict/error if another execution already started. Retry reuses the same item and approved metadata. Cover warnings do not replace audio success and do not offer whole-import retry on a ready item.

Only ready items offer download or inline preview. The server-owned ready-media read is [`master_download`](backend/lib/sound_shelf/library/audiobook/actions/master_download.ex), with the related trusted reads [`ready_master`](backend/lib/sound_shelf/library/audiobook/actions/ready_master.ex), [`probed_master`](backend/lib/sound_shelf/library/audiobook/actions/probed_master.ex), and [`MasterProbeGate`](backend/lib/sound_shelf/library/master_probe_gate.ex). The client never supplies a path. Download stays an attachment; preview is the same owned master inline with single byte ranges. [`audiobook_download_controller.ex`](backend/lib/sound_shelf_web/controllers/audiobook_download_controller.ex) returns 404 for an unknown/malformed ID, 409 for a non-ready audiobook, and 503 for an unavailable ready master; unavailable ready media is not success.

### Usability and request protection

Use labeled inputs, keyboard-accessible controls, clear focus/error behavior, and accessible status announcements. Long URLs/titles must remain readable without horizontal page overflow; the core workflow must work in narrow and desktop browser viewports.

Render metadata and diagnostics as escaped text. Preserve Phoenix CSRF, LiveView origin, and security-header protections. No application sign-in/accounts are added; the external restricted-access assumption does not justify disabling browser protections.

## Testing strategy and acceptance criteria

Use PhoenixTest with real Ash/database actions and deterministic Oban execution controls. Mock technical operations only where media execution is not the concern; the backend's real-media integration tests remain mandatory.

Automated coverage is required for each case:

1. **W1 — HLS approval:** The form edits/submits approved metadata plus the distinct playlist URL, rejects invalid fields without queuing work, disables repeated submission while pending, and navigates to the accepted item without a second approval. Unknown acceptance directs the user to check the library rather than automatically resubmitting.
2. **W2 — Upload approval:** File-picker/help guidance matches the backend allowlist. Supported files become durable before work is runnable; missing, mismatched, unsupported, and oversize files show actionable errors. File selection alone does not import. Pending/uncertain submission follows the same rules as HLS, and cleanup failure does not create another import.
3. **W3 — Library:** Both client origins appear in the paginated library/detail view. Empty, queued, working, retry-wait, ready, failed, needing-attention, and not-found cases render accurately; reload/reconnect reconstruct status. The compact list does not claim stages.
4. **W4 — Progress:** Live milestone changes reach the detail view without manual reload with stable absolute times and only the earlier milestones they prove. A prior attempt's milestone disappears as soon as a new attempt is claimed; retry-wait and stranded processing items present valid milestones only as history. No percentages, ETAs, fake heartbeats, stuck thresholds, or independently scheduled UI stages are introduced.
5. **W5 — Retry:** Only failed items can request retry; concurrency/double activation cannot start duplicate active work. Approved metadata and identity remain unchanged, and acceptance errors remain visible.
6. **W6 — Files and covers:** Ready items expose the correct master download; other states do not. Missing masters fail clearly. A ready audiobook with a cover warning or leftover staging files remains usable/downloadable without presenting whole-import failure.
7. **W7 — Safe accessible UI:** Untrusted metadata is escaped; browser protections reject unsafe mutations. Form errors, busy/status feedback, and controls are accessible, with automated markup/interaction assertions and no long-content overflow in the tested layouts.

The approved real-browser acceptance instructions remain requirements: perform real-browser HLS and upload flows, close/reopen the browser during processing, observe live progress and retry/error behavior, download/play a finished master, and check keyboard operation, narrow/desktop layout, console errors, and network failures, capturing secret-free evidence. They are not closed by the partial evidence below, and restating them here is not authorization for a new live run.

Tracked browser evidence is narrower than the full acceptance text:

- [backend/docs/web-import-verification.md](backend/docs/web-import-verification.md) records dated form behavior, acceptance observations, keyboard/focus/layout observations, and explicit unverified items. In particular, that record does not establish a real end-to-end HLS import, screen-reader announcements, or browser-independent backend continuation.
- [backend/docs/local-media.md#u14-real-browser-evidence-and-limits](backend/docs/local-media.md#u14-real-browser-evidence-and-limits) records generated/representative upload completion, browser close/reopen during processing, guarded retry, download, and native browser playback as documented there. It is technical playback evidence, not human listening quality evidence.
- [backend/docs/local-media.md#observed-result-on-the-authorized-recording](backend/docs/local-media.md#observed-result-on-the-authorized-recording) records historical standalone HLS acquisition only; it is not a browser/import completion claim.
- [backend/docs/local-media.md#the-hls-import-path](backend/docs/local-media.md#the-hls-import-path) records controlled HLS fixture execution through publication, not a live public-source browser journey.

Do not mark live HLS, accessibility, or browser requirements complete where those records leave them open.

## Boundaries

- **Always:** Follow [initiative boundaries](SPEC.md#boundaries), share backend actions/validations, keep the web app responsive during jobs, and distinguish audio failures from cover warnings.
- **Ask first:** Add library search/filtering beyond pagination, extra frontend dependencies, metadata editing after acceptance, deletion, accounts, or delivery integrations.
- **Never:** Add a second extension-approval screen, run encoding in request/LiveView processes, expose temporary files, invent progress estimates, or disable CSRF/origin protections.
