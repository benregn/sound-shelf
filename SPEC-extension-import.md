# Spec: Browser extension import

- Module id: `extension-import`
- Status: Approved product contract; implemented behavior and verification status are stated separately below
- Depends on: `audiobook-backend`
- Consumed by: no other product capability
- Initiative: [SPEC.md](SPEC.md)

## Objective

From an authorized Helsingør audiobook (`helsbib.dk`/`www.helsbib.dk`) book-details page, let the SoundShelf user send a completed recording plus editable metadata into the SoundShelf import pipeline as one explicit action. The popup is the one approval and review surface. The backend owns playlist acquisition, transcoding, normalization, storage, and processing from that point. Progress, retry, and completed-file download happen in the existing SoundShelf web library, not in the extension.

The implementation lives in `extension/`. Its narrower format-extraction requirements remain in [extension/SPEC.md](extension/SPEC.md); this file covers the product-facing import boundary. The explicit approval and configured backend submission flow described here is implemented; [extension/docs/verification.md](extension/docs/verification.md) records controlled coverage, partial installed-extension acceptance evidence, and remaining live gaps rather than establishing that every installed-toolbar or processing check is complete. Availability of status/retry APIs does not add extension polling, retry controls, or a progress dashboard to this scope.

## Tech stack and configuration

Use the existing extension structure: WXT, Svelte 5, TypeScript, pnpm, WXT built-in modules only, Vitest, and production builds. Do not add React, a broad permissions framework, or a separate browser automation service.

`WXT_SOUND_SHELF_BACKEND_ORIGIN` is optional and build-time only. It must be a bare HTTP/HTTPS origin with no userinfo, path, query, fragment, or wildcard; `http` is only accepted for loopback development hosts. Malformed values fail the build. When configured, [`wxt.config.ts`](extension/wxt.config.ts) grants one host permission for that scheme/hostname (Chrome host permissions cannot express a port, although requests use the exact origin). When unconfigured, the build has no backend host permission and remains extraction-only.

In all builds:

- permissions: `activeTab` only;
- no `storage`, `downloads`, cookies, or broad `*://` host permissions;
- the content script matches HTTPS `helsbib.dk` and `www.helsbib.dk`, top frame only (`all_frames: false`);
- no extension logic communicates with arbitrary pages or services.

## Extension behavior

### Activation, extraction, and review

The normal production path is the toolbar action. It opens the popup for the active tab in the current window and validates the actual tab URL before connecting to the content script. HTTPS `helsbib.dk` and `www.helsbib.dk` pages are supported; other pages report a plain unsupported-page error. The popup uses `browser.tabs.connect(tab.id, {frameId: 0})` and its typed extraction message parser before rendering extracted data. Test-driving selector parameters exist for controlled extension-page verification, but they are not the normal user flow.

The content script can automate the page's ordinary player within the authorized page and extract the completed HLS playlist URL plus suggested metadata. It never signs in, captures cookies, or downloads the recording. The extraction timeout is 10 seconds. If the page/player cannot be read, or the player or playlist identity is ambiguous or invalid, extraction reports an error rather than inventing a URL.

The popup shows one editable draft:

- required `title` and `author`;
- optional `series` (the extractor may hold name/number but submits one text field);
- optional details-page URL;
- optional cover URL.

The finished playlist URL itself is not editable. Import is disabled until nonblank title and author are present. The user can correct missing or poor suggestions; editing metadata is part of the approval, not a second backend approval.

Keyboard access to the review fields and controls is part of the acceptance contract. There is no manifest-defined dedicated keyboard command for opening the extension; do not describe the operator-assisted button-activation evidence as a custom shortcut implementation.

### Explicit submission

Choosing **Import** is the only submission. [`submit-import.ts`](extension/src/lib/submit-import.ts) sends exactly one `POST {configured-origin}/api/audiobooks` request:

- JSON:API document type `audiobooks` with `title`, `author`, `series`, `source_url`, `cover_image_url`, and `playlist_url`;
- `Content-Type: application/vnd.api+json` and `Accept: application/vnd.api+json`;
- `X-Sound-Shelf-Client: extension`;
- `credentials: "omit"`, `redirect: "error"`, and `referrerPolicy: "no-referrer"`;
- a 15-second timeout covering the response read/validation;
- no automatic retry.

This is the extension's only backend request. It creates a non-idempotent import through the backend's server-side acceptance adapter. It does not implement progress polling, import status browsing, repeated sync, or extension-side transcription.

### Outcome states

The popup has distinct pending, accepted, rejected, and uncertain states:

- **Pending:** editing and Import are locked while the one request is in flight.
- **Accepted:** only after a validated HTTP 201 JSON:API response whose resource type is `audiobooks`, ID is canonical lowercase UUIDv7, state is `processing`, and `web_path` is the same-origin `/audiobooks/<id>`. The popup locks the fields/actions and links to that item. Anything unexpected about a 201 is uncertain, not success.
- **Rejected:** HTTP 400/422 with native JSON:API errors maps `/data/attributes/...` pointers back to editable fields and focuses the first rejected field; HTTP 403 is forbidden; other definite 4xx responses are refused without implying that validation failed. The user can correct editable metadata and explicitly submit again.
- **Uncertain:** 5xx, timeout, unreachable backend, or an unverifiable response. The popup tells the user to check the SoundShelf library before importing again. It never retries automatically.
- **Unconfigured:** a build without a valid backend origin explains that Import is unavailable while extraction remains usable.

Closing the popup does not cancel committed backend work. Reopening performs a fresh extraction and shows no stale accepted state or replayed submission; submission lockout is per popup session only. Copy URL is a secondary action with its own transient accessible feedback and never submits an import.

## Backend and library boundary

Use exactly the [extension HTTP boundary](SPEC-audiobook-backend.md#extension-http-boundary): no extra endpoints, listing, upload, retry, or internal lifecycle actions. The backend owns validation, reservation, job insertion, media work, states, retry, and downloads. The web library is the later progress/result interface and must not ask the user to approve an extension import again.

The approved backend boundary includes the extension request marker. The extension sends it; as documented in the backend spec, the merged backend does not yet enforce its absence as a 403. Keep this as a documented residual backend gap rather than weakening either contract. Follow the backend's approved minimal request-protection contract: do not add an origin allowlist or CORS framework unless installed-extension verification proves CORS necessary; then permit only that exact extension origin and document the configuration.

## Testing strategy and acceptance criteria

Automated Vitest coverage and production build checks are required for the popup/content-script behavior. Any real Helsingør operation requires explicit operator authorization for that run. Never commit account details, cookies, signed media URLs, raw responses containing them, or recordings.

1. **E1 — Approval gate:** Extraction, popup opening, and editing never submit. All five metadata fields are visible and editable; the playlist URL and filename are absent from the popup. Missing title/author blocks Import but not valid extraction/copy. User edits determine submitted metadata; source-page and playlist URLs stay distinct, and no suggested filename/path is sent. The normal toolbar popup acts on the active tab in the current window and validates HTTPS Helsingør origin before extraction.
2. **E2 — Submission:** One explicit approval issues exactly one protected JSON:API request with the specified media type, resource type, attribute envelope, marker, no credentials, no redirects, no-referrer policy, and finite timeout to the configured backend. Repeated activation is disabled while pending. No content-script message can authorize arbitrary fetches or destinations, and unconfigured builds do not attempt a backend request.
3. **E3 — Acceptance:** Only a valid 201 JSON:API response with resource type `audiobooks`, canonical UUIDv7 identity, `processing` state, and relative/same-origin web path shows Import accepted and the item link. The popup stays open; no navigation happens automatically; further submission is disabled for that popup session. Success does not imply ready/completed audio. Malformed/unexpected success responses cannot show false success.
4. **E4 — Errors and uncertainty:** Native JSON:API `errors`, including field `source.pointer` values, map to actionable validation feedback and focus movement. Forbidden/configuration failure, unavailable backend, timeout, definite refusal, and unknown acceptance remain distinct. Editable data survives local rejection. Uncertain requests are never automatically replayed and direct the user to check the web library, not an API list endpoint.
5. **E5 — Lifetime:** An accepted import remains backend-owned when the popup/browser closes. Reopening performs a fresh extraction, does not replay an old approval, and introduces no persistent submission history or background progress feature.
6. **E6 — Safety and accessibility:** Untrusted text/links/responses cannot inject HTML or navigate outside the configured backend. Permissions remain constrained as described above. Import is the prominent primary action; Copy URL is secondary. Controls and feedback remain keyboard-accessible and robust with long metadata/URLs, with live-region feedback where implemented.
7. **E7 — Regression:** Existing supported-page extraction, ambiguity/staleness protection, timeout/cancellation, missing optional metadata, and production build behavior remain intact. Copy URL copies the exact hidden playlist URL and reports success only after the write succeeds; failure preserves the result and permits another explicit copy attempt. No extension-side media requests occur. Malformed identifiers/messages, missing/ambiguous players, unreadable pages, and invalid playlist URLs fail closed.
8. **E8 — Source and cover extraction:** The source-page URL identifies the current book-details page. An unambiguous cover URL from that page is prefilled; missing, malformed, or ambiguous cover data leaves the optional field blank without failing extraction or blocking Import. Edited/cleared cover values determine submission. Cover extraction stays bound to the current material, makes no image request, and does not broaden supported source domains.

The approved installed-extension acceptance instructions remain requirements: verify the installed Chrome extension on a representative helsbib.dk page with permission to use the signed-in session: check source/cover extraction, review/edit the visible fields, explicitly submit to the real backend, inspect the protected request/response, and confirm the popup stays open with acceptance feedback and a working item link. Confirm no automatic navigation or further submission after acceptance, close the popup, find the same item in the web library, and confirm processing continues. Check the primary/secondary button hierarchy, console/network failures, keyboard operation, and Copy URL regression. Do not save private session data or signed URLs as fixtures. These instructions are not closed by the narrower evidence below, and restating them here is not authorization for another live run.

Tracked verification evidence:

- [extension/docs/verification.md](extension/docs/verification.md) records repeated automated results and the authorized installed-extension same-day run. In the [installed-extension end-to-end run](extension/docs/verification.md#installed-extension-end-to-end-same-day-authorized-run), the configured popup was driven as an extension page with its `?tabUrl=` selector against a real authorized page: extraction ran through production content-script code, the operator supplied the missing author, exactly one POST was sent, a validated 201 was received, and the returned item URL opened successfully. That run proves acceptance/lifetime behavior, not a second real import or completed audio.
- The separate [toolbar action popup + keyboard + Copy URL record](extension/docs/verification.md#toolbar-action-popup--keyboard--copy-url-operator-assisted) covers real active-tab extraction, focus order, disabled-Import behavior, and trusted keyboard activation of Copy URL. It did not submit through the toolbar popup, did not keyboard-activate an enabled Import control, and did not verify exact clipboard equality. Keep those distinctions.
- [backend/docs/local-media.md#the-hls-import-path](backend/docs/local-media.md#the-hls-import-path) records controlled backend HLS import evidence, not extension-driven live acquisition. [backend/docs/local-media.md#observed-result-on-the-authorized-recording](backend/docs/local-media.md#observed-result-on-the-authorized-recording) is historical standalone acquisition evidence only, and [backend/docs/local-media.md#u14-real-browser-evidence-and-limits](backend/docs/local-media.md#u14-real-browser-evidence-and-limits) records upload/browser evidence rather than HLS. Do not combine those records into a completed extension-driven real HLS import.

## Boundaries

- **Always:** Follow [initiative boundaries](SPEC.md#boundaries), keep extraction limited to authorized pages, keep submission explicit, and preserve useful user-visible failure distinction without logging sensitive URLs/payloads.
- **Ask first:** Add a browser source, endpoint, permission, background service worker behavior, stored client state, progress polling, keyboard command, or page automation beyond the current player interaction.
- **Never:** Reproduce extraction/API types in backend code, extract media bytes or cookies, auto-import, retry without user intent, or treat the popup as the progress/download interface.
